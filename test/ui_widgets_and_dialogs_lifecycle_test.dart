import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:chewie/chewie.dart';
// ignore: implementation_imports
import 'package:chewie/src/center_play_button.dart';
// ignore: implementation_imports
import 'package:chewie/src/material/widgets/options_dialog.dart';
// ignore: implementation_imports
import 'package:chewie/src/material/widgets/playback_speed_dialog.dart';
// ignore: implementation_imports
import 'package:chewie/src/notifiers/index.dart' show PlayerNotifier;
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/main.dart' show globalOverlayServer;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_dialogs.dart'
    as detail_dialogs;
import 'package:grenade_helper/screens/grenade_detail/detail_step_widgets.dart';
import 'package:grenade_helper/screens/grenade_detail/video_player_widget.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_send_sections.dart';
import 'package:grenade_helper/screens/map/map_clustering.dart';
import 'package:grenade_helper/screens/map/map_favorites_and_tags_sheets.dart'
    as map_sheets;
import 'package:grenade_helper/screens/map/map_impact_dialogs.dart';
import 'package:grenade_helper/screens/map/map_providers.dart';
import 'package:grenade_helper/screens/settings_screen.dart';
import 'package:grenade_helper/screens/shell/liquid_glass_navigation_bar.dart';
import 'package:grenade_helper/screens/tag_manager/tag_manager_dialogs.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/color_picker_widget.dart';
import 'package:grenade_helper/widgets/grenade_tag_editor.dart';
import 'package:grenade_helper/widgets/instant_hide_desktop_video_controls.dart';
import 'package:grenade_helper/widgets/map_icon.dart';
import 'package:grenade_helper/widgets/path_image_provider.dart';
import 'package:grenade_helper/widgets/radar/radar_overlays.dart'
    show RadarCrosshairPainter;
import 'package:grenade_helper/widgets/radar_mini_map.dart';
import 'package:grenade_helper/widgets/video_controls/desktop_video_bottom_bar.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart' as provider
    show ChangeNotifierProvider, Provider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const List<int> _kValid1x1PngBytes = [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
];

Future<void> _initIsarCoreForUiTest() async {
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

Future<void> _closeAndDeleteDir(Directory dir, Isar isar) async {
  if (isar.isOpen) {
    await isar.close();
  }
  for (var i = 0; i < 15; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    if (!await dir.exists()) return;
    final hasLock = await dir
        .list(recursive: true, followLinks: false)
        .any((e) => e.path.endsWith('.isar-lck') || e.path.endsWith('.tmp'));
    if (!hasLock) break;
  }
  await Future<void>.delayed(const Duration(milliseconds: 30));
  if (await dir.exists()) {
    await dir.delete(recursive: true);
  }
}

Future<void> _waitDialogDismissed(WidgetTester tester) async {
  // 等待超过 200ms 的退场动画，确保控制器不会在动画期被提前释放
  await tester.pump(const Duration(milliseconds: 60));
  await tester.pump(const Duration(milliseconds: 260));
  await tester.pumpAndSettle();
}

class _FakeVideoPlayerController extends VideoPlayerController {
  int playCount = 0;
  int pauseCount = 0;

  _FakeVideoPlayerController() : super.file(File('fake_ui_video.mp4')) {
    value = const VideoPlayerValue(
      duration: Duration(seconds: 20),
      position: Duration(seconds: 2),
      size: Size(320, 180),
      isInitialized: true,
    );
  }

  @override
  Future<void> initialize() async {
    value = value.copyWith(isInitialized: true);
  }

  @override
  Future<void> play() async {
    playCount++;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    pauseCount++;
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    value = value.copyWith(position: position);
  }

  @override
  Future<void> setVolume(double volume) async {
    value = value.copyWith(volume: volume);
  }

  @override
  Future<void> setLooping(bool looping) async {
    value = value.copyWith(isLooping: looping);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    value = value.copyWith(playbackSpeed: speed);
  }
}

class _DelayedAndFailingTagService extends TagService {
  bool throwOnCreate = false;
  Completer<void>? pendingAddGate;
  Completer<void>? pendingReadTagIdsGate;
  int createTagCalls = 0;

  _DelayedAndFailingTagService(super.isar);

  @override
  Future<Set<int>> getGrenadeTagIds(int grenadeId) async {
    if (pendingReadTagIdsGate != null) {
      await pendingReadTagIdsGate!.future;
    }
    return super.getGrenadeTagIds(grenadeId);
  }

  @override
  Future<Tag> createTag(
    int mapId,
    String name,
    int color, {
    int dimension = TagDimension.custom,
  }) {
    createTagCalls++;
    if (throwOnCreate) {
      throw StateError('模拟创建标签失败');
    }
    return super.createTag(mapId, name, color, dimension: dimension);
  }

  @override
  Future<void> addTagToGrenade(int grenadeId, int tagId) async {
    if (pendingAddGate != null) {
      await pendingAddGate!.future;
    }
    await super.addTagToGrenade(grenadeId, tagId);
  }
}

class _RecordingOverlayIpcServer extends OverlayIpcServer {
  final List<String> recordedCommands = [];

  _RecordingOverlayIpcServer(Isar isar)
      : super(isar: isar, settingsService: SettingsService());

  @override
  void sendCommand(String command, [Map<String, dynamic>? args]) {
    recordedCommands.add(command);
  }
}

void main() {
  setUpAll(() async {
    await _initIsarCoreForUiTest();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('第六轮弹窗生命周期与收藏夹窄高适配回归', () {
    testWidgets('showLanManualSendDialog 提交与取消等待 >200ms 退场无控制器异常',
        (tester) async {
      (String, int)? result;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  result = await showLanManualSendDialog(
                    ctx,
                    initialHost: '192.168.1.10',
                    initialPort: '39527',
                  );
                },
                child: const Text('打开手动发送'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开手动发送'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '10.0.0.5');
      await tester.enterText(find.byType(TextField).last, '40001');
      await tester.tap(find.text('连接并发送'));
      await _waitDialogDismissed(tester);
      expect(result, ('10.0.0.5', 40001));
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('打开手动发送'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await _waitDialogDismissed(tester);
      expect(result, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('detail_dialogs 全部输入框弹窗关闭后等待 >200ms 退场无控制器释放异常',
        (tester) async {
      String? folderName;
      detail_dialogs.AddStepResult? addStepRes;
      detail_dialogs.EditStepResult? editStepRes;
      String? authorRes;
      detail_dialogs.EditSourceResult? sourceRes;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Wrap(
                children: [
                  ElevatedButton(
                    onPressed: () async {
                      folderName = await detail_dialogs
                          .showCreateFavoriteFolderDialog(ctx);
                    },
                    child: const Text('建夹'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      addStepRes = await detail_dialogs.showAddStepBottomSheet(
                        ctx,
                        initialTitle: '标题1',
                        initialDescription: '描述1',
                      );
                    },
                    child: const Text('加步骤'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      editStepRes =
                          await detail_dialogs.showEditStepBottomSheet(
                        ctx,
                        initialTitle: '原题',
                        initialDescription: '原述',
                      );
                    },
                    child: const Text('改步骤'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      authorRes =
                          await detail_dialogs.showEditAuthorBottomSheet(
                        ctx,
                        initialAuthor: '作者A',
                        authorHistory: const ['历史作者B'],
                        defaultAuthor: '匿名',
                      );
                    },
                    child: const Text('改作者'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      sourceRes =
                          await detail_dialogs.showEditSourceBottomSheet(
                        ctx,
                        initialUrl: 'https://example.com',
                        initialNote: '原出处',
                      );
                    },
                    child: const Text('改出处'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('建夹'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '  测试夹  ');
      await tester.tap(find.text('创建'));
      await _waitDialogDismissed(tester);
      expect(folderName, '测试夹');

      await tester.tap(find.text('加步骤'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存 (仅文字)'));
      await _waitDialogDismissed(tester);
      expect(addStepRes?.title, '标题1');

      await tester.tap(find.text('改步骤'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '新标题');
      await tester.tap(find.text('保存修改'));
      await _waitDialogDismissed(tester);
      expect(editStepRes?.title, '新标题');

      await tester.tap(find.text('改作者'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('历史作者B'));
      await tester.pump();
      await tester.tap(find.text('保存'));
      await _waitDialogDismissed(tester);
      expect(authorRes, '历史作者B');

      await tester.tap(find.text('改出处'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '新备注');
      await tester.tap(find.text('保存'));
      await _waitDialogDismissed(tester);
      expect(sourceRes?.note, '新备注');
      expect(tester.takeException(), isNull);
    });

    testWidgets('map_favorites_and_tags_sheets 新建收藏夹内联 errorText 且窄高选夹/移动夹不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(520, 320);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory dir;
      late Isar isar;
      late GameMap map;
      late Grenade grenade;
      late FavoriteFolderService folderService;
      final extraFolders = <FavoriteFolder>[];

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_fav_sheets_ui_');
        isar = await _openTestIsar(
          dir,
          'fav_sheets_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: '收藏测试烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
        });
        folderService = FavoriteFolderService(isar);
        final def = await folderService.getOrCreateDefaultFolder(map.id);
        extraFolders.add(def);
        for (var i = 1; i <= 10; i++) {
          extraFolders.add(await folderService.createFolder(map.id, '收藏夹_$i'));
        }
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      int? pickedFolderId;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Wrap(
                children: [
                  ElevatedButton(
                    onPressed: () => map_sheets.showCreateFavoriteFolderDialog(
                      hostContext: ctx,
                      gameMap: map,
                      folderService: folderService,
                    ),
                    child: const Text('新建收藏夹'),
                  ),
                  ElevatedButton(
                    onPressed: () => map_sheets.showRenameFavoriteFolderDialog(
                      hostContext: ctx,
                      folderService: folderService,
                      folder: extraFolders[1],
                    ),
                    child: const Text('重命名收藏夹'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      pickedFolderId =
                          await detail_dialogs.showFavoriteFolderPickerDialog(
                        ctx,
                        folderService: folderService,
                        mapId: map.id,
                      );
                    },
                    child: const Text('选夹'),
                  ),
                  ElevatedButton(
                    onPressed: () => map_sheets.showMoveFavoriteDialog(
                      hostContext: ctx,
                      gameMap: map,
                      folderService: folderService,
                      grenade: grenade,
                      currentFolderId: extraFolders.first.id,
                    ),
                    child: const Text('移夹'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1) 新建收藏夹：空名与重名均触发弹窗内联 errorText，而非关闭弹窗或崩溃
      await tester.tap(find.text('新建收藏夹'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(find.text('收藏夹名称不能为空'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '收藏夹_1');
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.textContaining('已存在').evaluate().isNotEmpty) break;
      }
      expect(find.textContaining('已存在'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '新自定义夹');
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byType(AlertDialog).evaluate().isEmpty) break;
      }
      await _waitDialogDismissed(tester);
      expect(tester.takeException(), isNull);

      // 2) 重命名收藏夹等待 >200ms 退场无控制器异常
      await tester.tap(find.text('重命名收藏夹'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '收藏夹_1_重命名');
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byType(AlertDialog).evaluate().isEmpty) break;
      }
      await _waitDialogDismissed(tester);
      expect(tester.takeException(), isNull);

      // 3) 窄高 320px 下打开选夹弹窗与移动弹窗，验证可滚动且无 RenderFlex 溢出
      await tester.tap(find.text('选夹'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.tap(find.text('确定'));
      await _waitDialogDismissed(tester);
      expect(pickedFolderId, isNotNull);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('移夹'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('移动到收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      await tester.tap(find.text('取消'));
      await _waitDialogDismissed(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('map_impact_dialogs 新建分组与重命名弹窗退场后无控制器释放异常', (tester) async {
      late Directory dir;
      late Isar isar;
      late MapLayer layer;
      late Grenade singleGrenade;
      late ImpactGroup existingGroup;
      late GrenadeCluster cluster;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_impact_dlg_life_');
        isar = await _openTestIsar(
          dir,
          'impact_dlg_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Dust2', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        singleGrenade = Grenade(
          title: '单爆点烟',
          type: GrenadeType.smoke,
          xRatio: 0.2,
          yRatio: 0.2,
        )
          ..description = '旧备注'
          ..impactXRatio = 0.5
          ..impactYRatio = 0.5;
        existingGroup = ImpactGroup(
          name: '原始分组',
          type: GrenadeType.smoke,
          impactXRatio: 0.5,
          impactYRatio: 0.5,
          layerId: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          existingGroup.layerId = layer.id;
          isar.impactGroups.putSync(existingGroup);
          isar.grenades.putSync(singleGrenade);
          singleGrenade.layer.value = layer;
          singleGrenade.layer.saveSync();
        });
        cluster = GrenadeCluster(
          xRatio: 0.5,
          yRatio: 0.5,
          grenades: [singleGrenade],
        );
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      var createdCount = 0;
      var renamedCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () => showAddImpactGroupDialog(
                      context: ctx,
                      isar: isar,
                      cluster: cluster,
                      layerId: layer.id,
                      setPanelState: (_) {},
                      onCreated: () => createdCount++,
                    ),
                    child: const Text('新增分组'),
                  ),
                  ElevatedButton(
                    onPressed: () => showRenameImpactPointDialog(
                      context: ctx,
                      isar: isar,
                      group: existingGroup,
                      onSuccess: () => renamedCount++,
                    ),
                    child: const Text('重命名分组'),
                  ),
                  ElevatedButton(
                    onPressed: () => showRenameImpactPointDialog(
                      context: ctx,
                      isar: isar,
                      grenade: singleGrenade,
                      onSuccess: () => renamedCount++,
                    ),
                    child: const Text('重命名爆点'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('新增分组'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '新增测试分组');
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 20 && createdCount == 0; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await _waitDialogDismissed(tester);
      expect(createdCount, 1);

      await tester.tap(find.text('重命名分组'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '改名分组');
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 20 && renamedCount < 1; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await _waitDialogDismissed(tester);
      expect(renamedCount, 1);

      await tester.tap(find.text('重命名爆点'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '新爆点描述');
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 20 && renamedCount < 2; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      await _waitDialogDismissed(tester);
      expect(renamedCount, 2);
      expect(tester.takeException(), isNull);
    });
  });

  group('第六轮视频交互、标签编辑器、色板与图像指纹回归', () {
    testWidgets(
        'InstantHideDesktopVideoControls 空安全 errorDescription、暂停/拖拽保显、指针取消清理与底栏防穿透',
        (tester) async {
      final videoController = _FakeVideoPlayerController();
      String? capturedErrorText;
      final chewieController = ChewieController(
        videoPlayerController: videoController,
        autoInitialize: false,
        autoPlay: false,
        showControlsOnInitialize: true,
        hideControlsTimer: const Duration(seconds: 2),
        customControls: const InstantHideDesktopVideoControls(),
        errorBuilder: (_, msg) {
          capturedErrorText = msg;
          return Text(msg);
        },
      );
      addTearDown(() async {
        chewieController.dispose();
        await videoController.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: Chewie(controller: chewieController),
            ),
          ),
        ),
      );
      await tester.pump();

      double bottomBarOpacity() {
        final bottomBar = find.byType(DesktopVideoBottomBar);
        final animated = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: bottomBar,
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        return animated.opacity;
      }

      // 1) 暂停态下经过 200ms 初始化与超出 hideControlsTimer(2s) 仍保持控制条显示
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 350));
      expect(bottomBarOpacity(), 1.0);

      await tester.pump(const Duration(milliseconds: 2200));
      expect(bottomBarOpacity(), 1.0);

      // 2) 播放态下先鼠标悬停显隐控制条，点击底部空白区域不应穿透触发暂停
      await videoController.play();
      await tester.pump();
      expect(videoController.value.isPlaying, isTrue);
      final progressBar = find.byType(MaterialVideoProgressBar);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(progressBar));
      await tester.pump(const Duration(milliseconds: 350));
      expect(bottomBarOpacity(), 1.0);

      final barRect = tester.getRect(find.byType(DesktopVideoBottomBar));
      await tester.tapAt(Offset(barRect.center.dx, barRect.top + 12));
      await tester.pump();
      expect(videoController.value.isPlaying, isTrue);

      // 3) 拖拽进度条期间保持显示，指针取消(onPointerCancel)清理拖拽态并在延时后自动隐藏
      final dragGesture =
          await tester.startGesture(tester.getCenter(progressBar));
      await dragGesture.moveBy(const Offset(30, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2200));
      expect(bottomBarOpacity(), 1.0);
      await dragGesture.cancel();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2100));
      await tester.pump(const Duration(milliseconds: 350));
      expect(bottomBarOpacity(), 0.0);

      // 4) hasError 为 true 且 errorDescription 为 null 时传递兜底错误文案不空异常
      final nullErrChewie = ChewieController(
        videoPlayerController: _NullErrorDescController(),
        autoInitialize: false,
        autoPlay: false,
        customControls: const InstantHideDesktopVideoControls(),
        errorBuilder: (_, msg) {
          capturedErrorText = msg;
          return Text(msg);
        },
      );
      addTearDown(nullErrChewie.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: Chewie(controller: nullErrChewie),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(capturedErrorText, '视频播放出错');
      expect(find.text('视频播放出错'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('VideoPlayerWidget 在帧绘制窗口销毁仍延后释放不抛异常', (tester) async {
      final fileA = File(p.join(Directory.current.path, 'vid_frame_a.mp4'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: VideoPlayerWidget(file: fileA)),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 80));
      await MediaHandleService.releaseLocalPaths([fileA.path]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrenadeTagEditor 快速建标异常兜底且 didUpdateWidget 等待挂起写入后重读',
        (tester) async {
      late Directory dir;
      late Isar isar;
      late GameMap map;
      late Grenade g1;
      late Grenade g2;
      late _DelayedAndFailingTagService tagService;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_tag_editor_ui_');
        isar = await _openTestIsar(
          dir,
          'tag_editor_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '道具1',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        g2 = Grenade(
          title: '道具2',
          type: GrenadeType.flash,
          team: TeamType.t,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
        tagService = _DelayedAndFailingTagService(isar);
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      var activeGrenadeId = g1.id;
      var activeTeam = TeamType.ct;
      late StateSetter rebuildParent;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildParent = setState;
                return GrenadeTagEditor(
                  grenadeId: activeGrenadeId,
                  mapId: map.id,
                  tagService: tagService,
                  grenadeTeam: activeTeam,
                );
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.byTooltip('快速创建标签').evaluate().isNotEmpty) break;
      }

      // 1) _createQuickTag 失败时显示 SnackBar 错误兜底而不抛未捕获异常
      tagService.throwOnCreate = true;
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '异常标签');
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(find.textContaining('模拟创建标签失败'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) 创建成功遇到挂起写入未完成期间，didUpdateWidget 应等待挂起写入结束后再重读
      tagService.throwOnCreate = false;
      tagService.pendingAddGate = Completer<void>();
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '排队标签');
      await tester.tap(find.text('创建'));
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      // 在 g1 写入尚在等待 gate 期间触发 didUpdateWidget（切换团队并等待写入完成后重读）
      rebuildParent(() => activeTeam = TeamType.t);
      await tester.pump();
      tagService.pendingAddGate!.complete();
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find
                .descendant(
                  of: find.byType(GrenadeTagEditor),
                  matching: find.text('排队标签'),
                )
                .evaluate()
                .isNotEmpty &&
            find.text('1 个已选').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(
        find.descendant(
          of: find.byType(GrenadeTagEditor),
          matching: find.text('排队标签'),
        ),
        findsOneWidget,
      );
      expect(find.text('1 个已选'), findsOneWidget);
      // 再次切换 grenadeId 并等待加载完成，验证切道具后不会错选旧道具标签且无挂起查询
      rebuildParent(() => activeGrenadeId = g2.id);
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
            find
                .descendant(
                  of: find.byType(GrenadeTagEditor),
                  matching: find.text('排队标签'),
                )
                .evaluate()
                .isNotEmpty) {
          break;
        }
      }
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('1 个已选'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagColorPicker 在 didUpdateWidget 更新 initialColor 时同步刷新选中态',
        (tester) async {
      var initialColor = presetColors[0];
      late StateSetter setOuterState;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                setOuterState = setState;
                return TagColorPicker(
                  initialColor: initialColor,
                  onColorSelected: (_) {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byIcon(Icons.check), findsOneWidget);

      setOuterState(() => initialColor = presetColors[4]);
      await tester.pump();
      final checkedTile = tester.widget<AnimatedContainer>(
        find.ancestor(
          of: find.byIcon(Icons.check),
          matching: find.byType(AnimatedContainer),
        ),
      );
      final decoration = checkedTile.decoration! as BoxDecoration;
      expect(decoration.color, Color(presetColors[4]));
      expect(tester.takeException(), isNull);
    });

    testWidgets('VersionedFileImage/MapIcon 同路径内容变化更新指纹键，RadarMiniMap 空缓存重载',
        (tester) async {
      late Directory dir;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_img_fingerprint_');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          if (await dir.exists()) await dir.delete(recursive: true);
        });
      });

      final pngFile = File(p.join(dir.path, 'radar.png'));
      final svgFile = File(p.join(dir.path, 'icon.svg'));
      expect(readFileVersionFingerprint(pngFile), isNull);
      expect(imageProviderFromPath(pngFile.path), isNull);

      // 1) 写入初始 SVG 与 PNG 后指纹有效，改写文件体积/内容后 VersionedFileImage 与 MapIcon 键更新
      await tester.runAsync(() async {
        await pngFile.writeAsBytes(_kValid1x1PngBytes, flush: true);
        await svgFile.writeAsString(
          '<svg viewBox="0 0 10 10"></svg>',
          flush: true,
        );
      });
      final p1 = imageProviderFromPath(pngFile.path) as VersionedFileImage;
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await pngFile.writeAsBytes([..._kValid1x1PngBytes, 0x00], flush: true);
      });
      final p2 = imageProviderFromPath(pngFile.path) as VersionedFileImage;
      expect(p1 == p2, isFalse);
      expect(p1.fileSize, isNot(p2.fileSize));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: MapIcon(path: svgFile.path, size: 32)),
        ),
      );
      await tester.pump();
      final firstSvgKey =
          tester.widget<SvgPicture>(find.byType(SvgPicture)).key;

      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await svgFile.writeAsString(
          '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="6"/></svg>',
          flush: true,
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: MapIcon(path: svgFile.path, size: 32)),
        ),
      );
      await tester.pump();
      final secondSvgKey =
          tester.widget<SvgPicture>(find.byType(SvgPicture)).key;
      expect(secondSvgKey, isNot(equals(firstSvgKey)));

      // 2) RadarMiniMap 初始文件缺失(_cachedMapImageProvider == null)，文件落地后同路径 rebuild 重载
      final delayedMapPath = p.join(dir.path, 'delayed_radar.png');
      late StateSetter rebuildRadar;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildRadar = setState;
                return RadarMiniMap(
                  key: const ValueKey('radar_fixed'),
                  mapAssetPath: delayedMapPath,
                  currentGrenade: null,
                  allGrenades: const [],
                  crosshairX: 0.5,
                  crosshairY: 0.5,
                  isSnapped: false,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Image), findsNothing);

      await tester.runAsync(() async {
        await File(delayedMapPath)
            .writeAsBytes(_kValid1x1PngBytes, flush: true);
      });
      // 保持同 key 与同路径字符串触发 didUpdateWidget 校验空缓存重载路径
      rebuildRadar(() {});
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('第七轮视频全屏、扩展维度、标签并发与指纹刷新回归', () {
    testWidgets(
        'InstantHideDesktopVideoControls 播放中进入全屏不触发构建期 setState 且安全退出全屏',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final videoController = _FakeVideoPlayerController();
      final chewieController = ChewieController(
        videoPlayerController: videoController,
        autoInitialize: false,
        autoPlay: false,
        showControlsOnInitialize: false,
        hideControlsTimer: const Duration(seconds: 2),
        customControls: const InstantHideDesktopVideoControls(),
      );
      addTearDown(() async {
        if (chewieController.isFullScreen) {
          chewieController.exitFullScreen();
        }
        chewieController.dispose();
        await videoController.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: Chewie(controller: chewieController),
            ),
          ),
        ),
      );
      await tester.pump();

      // 1) 起播后鼠标悬停唤出控制栏，点击底部全屏按钮进入全屏路由不抛构建期异常
      await videoController.play();
      await tester.pump();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));

      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isTrue);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) 全屏播放下先调用 exitFullScreen 弹出全屏路由，再卸载并帧末销毁控制器无残留报错
      chewieController.exitFullScreen();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 80));
      expect(tester.takeException(), isNull);
    });

    testWidgets('VideoPlayerWidget 切视频与释放句柄安全退场不留残留访问', (tester) async {
      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_switch_');
        fileA = File(p.join(tempDir.path, 'a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await MediaHandleService.releaseLocalPaths([fileA.path, fileB.path]);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var activeFile = fileA;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return VideoPlayerWidget(file: activeFile);
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // 切换视频与触发旧路径句柄释放均应安全退场且不抛异常
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      unawaited(MediaHandleService.releaseLocalPaths([fileA.path]));
      await tester.pump(const Duration(milliseconds: 80));

      unawaited(MediaHandleService.releaseLocalPaths([fileB.path]));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 80));
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagEditDialog 兼容未知扩展 dimension 不崩溃并正常保存回传', (tester) async {
      const unknownDim = 42;
      Map<String, dynamic>? dialogResult;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  dialogResult = await showDialog<Map<String, dynamic>>(
                    context: ctx,
                    builder: (_) => const TagEditDialog(
                      initialName: '扩展维度标',
                      initialColor: 0xFF4CAF50,
                      initialDimension: unknownDim,
                    ),
                  );
                },
                child: const Text('打开编辑'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开编辑'));
      await tester.pumpAndSettle();
      expect(find.text('编辑标签'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('保存'));
      await _waitDialogDismissed(tester);
      expect(dialogResult?['action'], 'save');
      expect(dialogResult?['dimension'], unknownDim);
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrenadeTagEditor 并发写入作废旧 _loadData 不回退，且快速建标回调校验 grenadeId',
        (tester) async {
      late Directory dir;
      late Isar isar;
      late GameMap map;
      late Grenade g1;
      late Grenade g2;
      late Tag tagA;
      late _DelayedAndFailingTagService tagService;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_tag_race_');
        isar = await _openTestIsar(
          dir,
          'tag_race_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Inferno', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        g1 = Grenade(
          title: '竞态道具1',
          type: GrenadeType.smoke,
          team: TeamType.ct,
          xRatio: 0.2,
          yRatio: 0.2,
        );
        g2 = Grenade(
          title: '竞态道具2',
          type: GrenadeType.flash,
          team: TeamType.ct,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        tagA = Tag(
          tagUuid: 'race-tag-a',
          name: '标签A',
          colorValue: 0xFF4CAF50,
          dimension: TagDimension.custom,
          mapId: 0,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          map.layers.add(layer);
          map.layers.saveSync();
          tagA.mapId = map.id;
          isar.tags.putSync(tagA);
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
        });
        tagService = _DelayedAndFailingTagService(isar);
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      var activeGrenadeId = g1.id;
      var activeTeam = TeamType.ct;
      late StateSetter rebuildParent;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildParent = setState;
                return GrenadeTagEditor(
                  grenadeId: activeGrenadeId,
                  mapId: map.id,
                  tagService: tagService,
                  grenadeTeam: activeTeam,
                );
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('标签A').evaluate().isNotEmpty) break;
      }

      // 1) 旧 _loadData 在读库途中，并发点击标签触发 _enqueueWrite 作废旧读取代数
      tagService.pendingReadTagIdsGate = Completer<void>();
      rebuildParent(() => activeTeam = TeamType.t);
      await tester.pump();
      await tester.tap(find.text('标签A'));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('1 个已选').evaluate().isNotEmpty) break;
      }
      expect(find.text('1 个已选'), findsOneWidget);

      // 放行旧读取后应因 generation 已作废而跳过回退，保留最新选中态
      tagService.pendingReadTagIdsGate!.complete();
      tagService.pendingReadTagIdsGate = null;
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.text('1 个已选'), findsOneWidget);

      // 2) 前序写入阻塞队列期间发起快速建标并切到 g2，校验目标 ID 拦截错写
      tagService.pendingAddGate = Completer<void>();
      await tester.tap(find.text('标签A'));
      await tester.pump();
      final callsBeforeQuick = tagService.createTagCalls;
      await tester.tap(find.byTooltip('快速创建标签'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '跨道具防串标');
      await tester.tap(find.text('创建'));
      await tester.pump(const Duration(milliseconds: 280));
      rebuildParent(() => activeGrenadeId = g2.id);
      await tester.pump();

      tagService.pendingAddGate!.complete();
      tagService.pendingAddGate = null;
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(tagService.createTagCalls, callsBeforeQuick);
      expect(isar.grenadeTags.filter().grenadeIdEqualTo(g2.id).countSync(), 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('TagManagerScreen 增删改标签及重命名分组触发悬浮窗 reload_data',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      late Directory dir;
      late Isar isar;
      late GameMap map;
      late _RecordingOverlayIpcServer overlaySpy;
      final previousOverlayServer = globalOverlayServer;

      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_tag_mgr_reload_');
        isar = await _openTestIsar(
          dir,
          'tag_mgr_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
        });
        overlaySpy = _RecordingOverlayIpcServer(isar);
        globalOverlayServer = overlaySpy;
      });
      addTearDown(() async {
        globalOverlayServer = previousOverlayServer;
        await tester.runAsync(() => overlaySpy.dispose());
        await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
      });

      Future<void> waitForDialogTextField() async {
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(TextField).evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
      }

      Future<void> waitDialogAndLoadDone(int expectedReloadCount) async {
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          final done =
              overlaySpy.recordedCommands.length >= expectedReloadCount &&
                  find.byType(AlertDialog).evaluate().isEmpty &&
                  find.byType(CircularProgressIndicator).evaluate().isEmpty;
          if (done) break;
        }
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 280));
      }

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: TagManagerScreen(mapId: map.id, mapName: map.name),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.byTooltip('新建标签').evaluate().isNotEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          break;
        }
      }

      // 1) 新建标签触发 reload_data
      await tester.tap(find.byTooltip('新建标签'));
      await waitForDialogTextField();
      await tester.enterText(find.byType(TextField), '同步新建标');
      await tester.tap(find.text('创建'));
      await waitDialogAndLoadDone(1);
      expect(overlaySpy.recordedCommands, hasLength(1));
      expect(overlaySpy.recordedCommands.last, 'reload_data');

      // 2) 编辑标签触发 reload_data
      await tester.ensureVisible(find.text('同步新建标'));
      await tester.pump();
      await tester.tap(find.text('同步新建标'));
      await waitForDialogTextField();
      await tester.enterText(find.byType(TextField), '同步已改标');
      await tester.tap(find.text('保存'));
      await waitDialogAndLoadDone(2);
      expect(overlaySpy.recordedCommands, hasLength(2));

      // 3) 重命名分组触发 reload_data
      await tester.ensureVisible(find.byIcon(Icons.edit).first);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.edit).first);
      await waitForDialogTextField();
      await tester.enterText(find.byType(TextField), '自定义分组名');
      await tester.tap(find.text('保存'));
      await waitDialogAndLoadDone(3);
      expect(overlaySpy.recordedCommands, hasLength(3));

      // 4) 删除标签触发 reload_data
      await tester.ensureVisible(find.text('同步已改标'));
      await tester.pump();
      await tester.longPress(find.text('同步已改标'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.text('删除').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await waitDialogAndLoadDone(4);
      expect(
          overlaySpy.recordedCommands, equals(List.filled(4, 'reload_data')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('readFileVersionFingerprint 拦截 0 字节文件且 RadarMiniMap 快照变更重载新图指纹',
        (tester) async {
      late Directory dir;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('gh_zero_and_radar_');
      });
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.runAsync(() async {
          for (var i = 0; i < 10; i++) {
            if (!await dir.exists()) return;
            try {
              await dir.delete(recursive: true);
              return;
            } on FileSystemException {
              if (i == 9) rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
        });
      });

      final emptyFile = File(p.join(dir.path, 'empty.png'))..createSync();
      expect(readFileVersionFingerprint(emptyFile), isNull);
      expect(imageProviderFromPath(emptyFile.path), isNull);
      expect(readFileVersionFingerprint(File(dir.path)), isNull);

      final radarFile = File(p.join(dir.path, 'radar_live.png'));
      await tester.runAsync(() async {
        await radarFile.writeAsBytes(_kValid1x1PngBytes, flush: true);
      });

      var grenades = <OverlayGrenadeItem>[
        const OverlayGrenadeItem(
          id: 1,
          title: '烟1',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
          steps: [],
        ),
      ];
      late StateSetter rebuildRadar;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuildRadar = setState;
                return RadarMiniMap(
                  key: const ValueKey('radar_snapshot_watch'),
                  mapAssetPath: radarFile.path,
                  currentGrenade: grenades.first,
                  allGrenades: grenades,
                  crosshairX: 0.3,
                  crosshairY: 0.3,
                  isSnapped: true,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      final firstImage =
          tester.widget<Image>(find.byType(Image)).image as VersionedFileImage;
      expect(firstImage.fileSize, _kValid1x1PngBytes.length);

      // 同路径覆写新图并仅更换 allGrenades 快照引用，校验 RadarMiniMap 重读新指纹
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await radarFile.writeAsBytes(
          [..._kValid1x1PngBytes, 0x00, 0x01],
          flush: true,
        );
      });
      rebuildRadar(() {
        grenades = List<OverlayGrenadeItem>.from(grenades);
      });
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }

      final secondImage =
          tester.widget<Image>(find.byType(Image)).image as VersionedFileImage;
      expect(secondImage, isNot(equals(firstImage)));
      expect(secondImage.fileSize, _kValid1x1PngBytes.length + 2);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      expect(tester.takeException(), isNull);
    });
  });

  group('第八轮视频全屏安全退场与卸载弹路由回归', () {
    testWidgets(
        'VideoPlayerWidget 全屏播放期间切视频与句柄释放延迟安全退场且不触发 used after being disposed',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_fs_exit_');
        fileA = File(p.join(tempDir.path, 'fs_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'fs_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var activeFile = fileA;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return VideoPlayerWidget(file: activeFile);
                  },
                ),
              ),
            ),
          ),
        ),
      );

      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      expect(find.byType(Chewie), findsOneWidget);
      final chewieA = tester.widget<Chewie>(find.byType(Chewie)).controller;

      // 悬停唤出控制条并点击全屏按钮真实推入 Chewie 全屏路由
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieA.isFullScreen, isTrue);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
      final playerAId = fakePlatform.createdPlayerIds.single;

      // 1) 全屏期间切换视频：先退全屏并等待退场动画完成，期间不提前销毁旧播放器
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(fakePlatform.disposedPlayerIds, isNot(contains(playerAId)));

      await tester.pump(const Duration(milliseconds: 320));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(playerAId) &&
            fakePlatform.createdPlayerIds.length >= 2 &&
            find.byType(Chewie).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(tester.takeException(), isNull);
      expect(fakePlatform.disposedPlayerIds, contains(playerAId));
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);

      // 2) 新视频再次进入全屏后触发外部句柄释放，应安全退场且不留销毁后访问异常
      final chewieB = tester.widget<Chewie>(find.byType(Chewie)).controller;
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieB.isFullScreen, isTrue);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
      final playerBId = fakePlatform.createdPlayerIds.last;

      var releasedDone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileB.path])
            .whenComplete(() => releasedDone = true),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(fakePlatform.disposedPlayerIds, isNot(contains(playerBId)));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (releasedDone &&
            find.byIcon(Icons.fullscreen_exit).evaluate().isEmpty) {
          break;
        }
      }
      expect(releasedDone, isTrue);
      expect(fakePlatform.disposedPlayerIds, contains(playerBId));
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('VideoPlayerWidget 全屏播放期间父组件卸载自动弹出全屏路由并延后销毁控制器',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_fs_disp_');
        fileA = File(p.join(tempDir.path, 'fs_dispose.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var showVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(file: fileA)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );

      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      expect(find.byType(Chewie), findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(navKey.currentState!.canPop(), isTrue);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
      final playerId = fakePlatform.createdPlayerIds.single;

      // 保持 MaterialApp 根导航存活，仅移除父容器内 VideoPlayerWidget 触发 dispose
      rebuildHost(() => showVideo = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
          fakePlatform.pauseCountByPlayer[playerId], greaterThanOrEqualTo(1));
      expect(fakePlatform.disposedPlayerIds, isNot(contains(playerId)));

      await tester.pump(const Duration(milliseconds: 320));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(playerId) &&
            !navKey.currentState!.canPop()) {
          break;
        }
      }
      expect(tester.takeException(), isNull);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(find.byType(Chewie), findsNothing);
      expect(fakePlatform.disposedPlayerIds, contains(playerId));
    });

    testWidgets('showTagFilterSheet 数据库查询异步挂起期间宿主卸载退页不抛 StateError',
        (tester) async {
      late Directory tempDir;
      late Isar isar;
      late GameMap map;
      late MapLayer layer;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_tag_sheet_disp_');
        isar = await _openTestIsar(
          tempDir,
          'tag_sheet_disp_${DateTime.now().microsecondsSinceEpoch}',
        );
        map = GameMap(name: 'Mirage', backgroundPath: '');
        layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.put(map);
          await isar.mapLayers.put(layer);
          layer.map.value = map;
          await layer.map.save();
          map.layers.add(layer);
          await map.layers.save();
        });
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
      });

      var showCallerHost = true;
      late StateSetter rebuildRoot;
      late ProviderContainer rootContainer;
      var sheetCompleted = false;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            isarProvider.overrideWithValue(isar),
            selectedTagIdsProvider.overrideWith((_) => {99999}),
          ],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Consumer(
              builder: (ctx, ref, _) {
                rootContainer = ProviderScope.containerOf(ctx);
                return StatefulBuilder(
                  builder: (_, setState) {
                    rebuildRoot = setState;
                    return showCallerHost
                        ? Consumer(
                            builder: (callerCtx, callerRef, __) => Scaffold(
                              body: Center(
                                child: ElevatedButton(
                                  onPressed: () {
                                    unawaited(
                                      map_sheets
                                          .showTagFilterSheet(
                                            hostContext: callerCtx,
                                            ref: callerRef,
                                            gameMap: map,
                                            layerId: layer.id,
                                          )
                                          .whenComplete(
                                              () => sheetCompleted = true),
                                    );
                                  },
                                  child: const Text('打开标签筛选'),
                                ),
                              ),
                            ),
                          )
                        : const Scaffold(body: Center(child: Text('宿主已退页')));
                  },
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开标签筛选'));
      // 立即卸载调用方 Consumer，使 hostContext.mounted == false 且 callerRef 失效
      rebuildRoot(() => showCallerHost = false);
      await tester.pump();
      expect(find.text('宿主已退页'), findsOneWidget);

      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (sheetCompleted) break;
      }
      expect(sheetCompleted, isTrue);
      expect(tester.takeException(), isNull);
      expect(find.text('标签筛选'), findsNothing);
      expect(rootContainer.read(selectedTagIdsProvider), equals({99999}));
    });

    testWidgets('VideoPlayerWidget 全屏叠弹窗卸载与外部弹出全屏后卸载安全，跨720断点不重建状态',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_guard_720_');
        fileA = File(p.join(tempDir.path, 'guard.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // ① 全屏播放叠加 ModalBottomSheet 时父组件卸载，一并关闭弹窗与全屏路由且无残留
      var showVideo1 = true;
      late StateSetter rebuild1;
      final navKey1 = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey1,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuild1 = setState;
                    return showVideo1
                        ? VideoPlayerWidget(file: fileA)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      unawaited(
        showModalBottomSheet<void>(
          context: navKey1.currentContext!,
          builder: (_) => const SizedBox(
            height: 160,
            child: Center(child: Text('倍速弹窗')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('倍速弹窗'), findsOneWidget);
      final player1 = fakePlatform.createdPlayerIds.single;

      rebuild1(() => showVideo1 = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (fakePlatform.disposedPlayerIds.contains(player1) &&
            !navKey1.currentState!.canPop() &&
            find.text('倍速弹窗').evaluate().isEmpty &&
            find.byIcon(Icons.fullscreen_exit).evaluate().isEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('倍速弹窗'), findsNothing);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(navKey1.currentState!.canPop(), isFalse);
      expect(fakePlatform.disposedPlayerIds, contains(player1));

      // ② 全屏路由已被外部弹出且栈顶为其他业务页时卸载 VideoPlayerWidget，不误弹底层业务页
      var showVideo2 = true;
      late StateSetter rebuild2;
      final navKey2 = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey2,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuild2 = setState;
                    return showVideo2
                        ? VideoPlayerWidget(file: fileA)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      navKey2.currentState!.pop();
      await tester.pumpAndSettle();
      unawaited(
        navKey2.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Center(child: Text('底层业务页面'))),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('底层业务页面'), findsOneWidget);

      rebuild2(() => showVideo2 = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(tester.takeException(), isNull);
      expect(find.text('底层业务页面'), findsOneWidget);
      expect(navKey2.currentState!.canPop(), isTrue);

      // ③ 窗口宽度跨越 720 断点切换 GrenadeResponsiveStepLayout 时 VideoPlayerWidgetState 保持存活
      var layoutWidth = 600.0;
      late StateSetter rebuild3;
      final step = GrenadeStep(title: '步骤1', description: '看点', stepIndex: 0)
        ..id = 1;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                rebuild3 = setState;
                return SizedBox(
                  width: layoutWidth,
                  height: 700,
                  child: GrenadeResponsiveStepLayout(
                    steps: [step],
                    onSelectStep: (_) {},
                    content: SizedBox(
                      height: 300,
                      child: VideoPlayerWidget(file: fileA),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final createdBeforeSwitch = fakePlatform.createdPlayerIds.length;
      final stateNarrow =
          tester.state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));

      rebuild3(() => layoutWidth = 1000.0);
      await tester.pump();
      final stateWide =
          tester.state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
      expect(identical(stateWide, stateNarrow), isTrue);
      expect(fakePlatform.createdPlayerIds.length, createdBeforeSwitch);

      rebuild3(() => layoutWidth = 600.0);
      await tester.pump();
      final stateBackNarrow =
          tester.state<VideoPlayerWidgetState>(find.byType(VideoPlayerWidget));
      expect(identical(stateBackNarrow, stateNarrow), isTrue);
      expect(fakePlatform.createdPlayerIds.length, createdBeforeSwitch);
      expect(tester.takeException(), isNull);
    });

    testWidgets('VideoPlayerWidget 切至文件B销毁旧文件A窗口期外部释放A句柄不误杀新视频B',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_switch_rel_');
        fileA = File(p.join(tempDir.path, 'switch_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'switch_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var activeFile = fileA;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return VideoPlayerWidget(file: activeFile);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final playerAId = fakePlatform.createdPlayerIds.single;

      final disposeGateA = Completer<void>();
      addTearDown(() {
        if (!disposeGateA.isCompleted) {
          disposeGateA.complete();
        }
      });
      fakePlatform.disposeGateBuilder =
          (id) => id == playerAId ? disposeGateA : null;

      // 切换至文件 B，旧控制器 A 在异步销毁窗口期卡在 disposeGateA 上
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(playerAId)) break;
      }
      expect(fakePlatform.disposedPlayerIds, contains(playerAId));

      // 在销毁 A 的异步窗口期内触发外部释放 fileA 句柄，不应中断新视频 B 初始化
      var releaseDone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileA.path])
            .whenComplete(() => releaseDone = true),
      );
      await tester.pump();

      disposeGateA.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseDone &&
            fakePlatform.createdPlayerIds.length >= 2 &&
            find.byType(Chewie).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(releaseDone, isTrue);
      expect(fakePlatform.createdPlayerIds, hasLength(2));
      expect(find.byType(Chewie), findsOneWidget);
      expect(find.textContaining('播放失败'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十轮视频全屏防重入、超时切视频与并发加载释放回归', () {
    testWidgets(
        'VideoPlayerWidget 点击进入全屏后同一帧路由首帧未 build 前卸载不抛 ValueNotifier 异常且不残留全屏路由',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_same_frame_');
        fileA = File(p.join(tempDir.path, 'same_frame.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var showVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(file: fileA)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final playerId = fakePlatform.createdPlayerIds.single;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));

      // 点击进入全屏后在路由首帧尚未构建前同一帧立刻卸载播放组件
      await tester.tap(find.byIcon(Icons.fullscreen));
      rebuildHost(() => showVideo = false);
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (fakePlatform.disposedPlayerIds.contains(playerId) &&
            !navKey.currentState!.canPop()) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(fakePlatform.disposedPlayerIds, contains(playerId));
    });

    testWidgets('VideoPlayerWidget 非卸载退出全屏期间立即屏蔽全屏内容拦截重入，超时切视频不反向翻开旧全屏路由',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_exit_shield_');
        fileA = File(p.join(tempDir.path, 'exit_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'exit_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var activeFile = fileA;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return VideoPlayerWidget(file: activeFile);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final playerAId = fakePlatform.createdPlayerIds.single;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 非卸载切至视频 B 触发退出全屏，退场首帧内立即将旧全屏路由屏蔽为纯黑并阻止二次点击全屏重入
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.descendant(
          of: find.byType(Scaffold).last,
          matching: find.byIcon(Icons.fullscreen_exit),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(Scaffold).last,
          matching: find.byType(ChewieControllerProvider),
        ),
        findsNothing,
      );
      expect(find.byIcon(Icons.fullscreen).hitTestable(), findsNothing);
      final remainingFullBtn = find.byIcon(Icons.fullscreen_exit);
      if (remainingFullBtn.evaluate().isNotEmpty) {
        await tester.tap(remainingFullBtn.first, warnIfMissed: false);
        await tester.pump();
      }

      // 单步跨越 400ms 退场等待超时阈值触发 removeRoute，确保旧路由销毁且新视频不会反向翻开旧全屏路由
      await tester.pump(const Duration(milliseconds: 450));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(playerAId) &&
            fakePlatform.createdPlayerIds.length >= 2 &&
            find.byType(Chewie).evaluate().isNotEmpty) {
          break;
        }
      }

      expect(tester.takeException(), isNull);
      expect(fakePlatform.disposedPlayerIds, contains(playerAId));
      expect(fakePlatform.createdPlayerIds, hasLength(2));
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(find.byType(Chewie), findsOneWidget);
    });

    testWidgets(
        'VideoPlayerWidget 切视频 A 到 B 且 A 仍在 initialize 挂起期，释放 A 等待销毁且同窗口释放 B 中止 B 加载',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_init_rel_');
        fileA = File(p.join(tempDir.path, 'init_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'init_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // ① A 初始化挂起期间切至 B 并立即释放 A：等待 A 初始化退场与旧控制器销毁完成后正常加载 B
      final createGateA1 = Completer<void>();
      final disposeGateA1 = Completer<void>();
      addTearDown(() {
        if (!createGateA1.isCompleted) createGateA1.complete();
        if (!disposeGateA1.isCompleted) disposeGateA1.complete();
      });
      fakePlatform.createGateBuilder = (_, ds) {
        if ((ds.uri ?? '').contains('init_a.mp4') &&
            !createGateA1.isCompleted) {
          return createGateA1;
        }
        return null;
      };

      var activeFile1 = fileA;
      late StateSetter rebuild1;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuild1 = setState;
                    return VideoPlayerWidget(file: activeFile1);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final playerA1 = fakePlatform.createdPlayerIds.single;
      fakePlatform.disposeGateBuilder =
          (id) => id == playerA1 ? disposeGateA1 : null;

      rebuild1(() => activeFile1 = fileB);
      await tester.pump();

      var releaseADone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileA.path])
            .whenComplete(() => releaseADone = true),
      );
      await tester.pump();
      expect(releaseADone, isFalse);

      createGateA1.complete();
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(playerA1)) break;
      }
      expect(fakePlatform.disposedPlayerIds, contains(playerA1));
      expect(releaseADone, isFalse);

      disposeGateA1.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseADone &&
            fakePlatform.createdPlayerIds.length >= 2 &&
            find.byType(Chewie).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(releaseADone, isTrue);
      expect(fakePlatform.createdPlayerIds, hasLength(2));
      expect(find.byType(Chewie), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 250));

      // ② A 初始化挂起期间切至 B 并同窗口释放 B：等待 A 清理完毕同时直接中止 B 加载
      final createGateA2 = Completer<void>();
      addTearDown(() {
        if (!createGateA2.isCompleted) createGateA2.complete();
      });
      fakePlatform.createGateBuilder = (_, ds) {
        if ((ds.uri ?? '').contains('init_a.mp4') &&
            !createGateA2.isCompleted) {
          return createGateA2;
        }
        return null;
      };
      fakePlatform.disposeGateBuilder = null;

      var activeFile2 = fileA;
      late StateSetter rebuild2;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuild2 = setState;
                    return VideoPlayerWidget(file: activeFile2);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final playerA2 = fakePlatform.createdPlayerIds.last;
      final countBeforeB = fakePlatform.createdPlayerIds.length;

      rebuild2(() => activeFile2 = fileB);
      await tester.pump();

      var releaseBDone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileB.path])
            .whenComplete(() => releaseBDone = true),
      );
      await tester.pump();
      expect(releaseBDone, isFalse);

      createGateA2.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseBDone && fakePlatform.disposedPlayerIds.contains(playerA2)) {
          break;
        }
      }

      expect(releaseBDone, isTrue);
      expect(fakePlatform.disposedPlayerIds, contains(playerA2));
      expect(fakePlatform.createdPlayerIds.length, countBeforeB);
      expect(find.byType(Chewie), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十一轮视频全屏锁定、Notifier销毁防护与句柄清理等待回归', () {
    testWidgets('VideoPlayerWidget 全屏播放中同帧卸载父组件不因锁树期同步 pause 触发异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_vid_fs_play_dispose_');
        videoFile = File(p.join(tempDir.path, 'fs_play.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var showVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      final playerKey = GlobalKey<VideoPlayerWidgetState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(key: playerKey, file: videoFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      final playerId = fakePlatform.createdPlayerIds.single;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 进入全屏后再起播，确保全屏子树在 isPlaying == true 态监听视频控制器
      playerKey.currentState!.togglePlayPause();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester
            .widget<VideoPlayer>(find.byType(VideoPlayer).first)
            .controller
            .value
            .isPlaying,
        isTrue,
      );

      rebuildHost(() => showVideo = false);
      await tester.pump();
      expect(tester.takeException(), isNull);

      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (fakePlatform.disposedPlayerIds.contains(playerId) &&
            !navKey.currentState!.canPop()) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
          fakePlatform.pauseCountByPlayer[playerId], greaterThanOrEqualTo(1));
      expect(fakePlatform.disposedPlayerIds, contains(playerId));
      expect(navKey.currentState!.canPop(), isFalse);
    });

    testWidgets(
        '全屏控制栏在宿主失活或共享 PlayerNotifier 已销毁后响应 postFrameCallback、_initTimer 与悬停不崩溃',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_vid_notifier_guard_');
        videoFile = File(p.join(tempDir.path, 'guard.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // ① 真实全屏打开且 200ms 初始化计时未到前卸载宿主，同时派发悬停与按键推进窗口
      var showHostVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showHostVideo
                        ? VideoPlayerWidget(file: videoFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byIcon(Icons.fullscreen_exit), findsAtLeastNWidgets(1));

      rebuildHost(() => showHostVideo = false);
      await mouse.moveTo(const Offset(640, 360));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (!navKey.currentState!.canPop()) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.takeException(), isNull);
      expect(navKey.currentState!.canPop(), isFalse);

      // ② 直接销毁共享 PlayerNotifier 后在同一控件存活期间触发 postFrameCallback、_initTimer 与悬停
      final vc1 = VideoPlayerController.file(videoFile);
      final vc2 = VideoPlayerController.file(videoFile);
      await tester.runAsync(() async {
        await vc1.initialize();
        await vc2.initialize();
      });
      final cc1 = ChewieController(
        videoPlayerController: vc1,
        autoPlay: false,
        showControlsOnInitialize: true,
      );
      final cc2 = ChewieController(
        videoPlayerController: vc2,
        autoPlay: true,
        showControlsOnInitialize: true,
      );
      final notifier = PlayerNotifier.init();
      var notifierDisposed = false;
      void disposeNotifierOnce() {
        if (notifierDisposed) return;
        notifierDisposed = true;
        notifier.dispose();
      }

      var controllersCleaned = false;
      Future<void> cleanupControllers() async {
        if (controllersCleaned) return;
        controllersCleaned = true;
        cc1.dispose();
        cc2.dispose();
        await vc1.dispose();
        await vc2.dispose();
        disposeNotifierOnce();
      }

      addTearDown(() async {
        await tester.runAsync(cleanupControllers);
      });

      var hostActive = true;
      var activeChewie = cc1;
      late StateSetter rebuildControls;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: provider.ChangeNotifierProvider<PlayerNotifier>.value(
              value: notifier,
              child: StatefulBuilder(
                builder: (_, setState) {
                  rebuildControls = setState;
                  return ChewieControllerProvider(
                    controller: activeChewie,
                    child: SizedBox(
                      width: 640,
                      height: 360,
                      child: InstantHideDesktopVideoControls(
                        isHostActive: () => hostActive,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 先排队一条置位回调，同帧切换 autoPlay 控制器以注册 postFrameCallback，确保回调执行前 notifier 已销毁
      WidgetsBinding.instance.addPostFrameCallback((_) {
        hostActive = false;
        disposeNotifierOnce();
      });
      rebuildControls(() => activeChewie = cc2);
      await tester.pump();

      await mouse.moveTo(const Offset(320, 180));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(cleanupControllers);
    });

    testWidgets(
        'VideoPlayerWidget 进入 dispose 后在延迟释放或初始化收尾窗口调用 MediaHandleService.releaseLocalPaths 会等待销毁完成',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_dispose_wait_');
        fileA = File(p.join(tempDir.path, 'dispose_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'dispose_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // ① 已就绪播放器在 dispose() 帧末等待或平台释放尚未完结时，releaseLocalPaths 不可 0ms 放行
      final disposeGateA = Completer<void>();
      addTearDown(() {
        if (!disposeGateA.isCompleted) disposeGateA.complete();
      });
      fakePlatform.disposeGateBuilder = (playerId) =>
          playerId == 1 && !disposeGateA.isCompleted ? disposeGateA : null;

      var showA = true;
      late StateSetter rebuildA;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildA = setState;
                    return showA
                        ? VideoPlayerWidget(file: fileA)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      expect(fakePlatform.createdPlayerIds, equals([1]));

      rebuildA(() => showA = false);
      await tester.pump();
      var releaseADone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileA.path])
            .whenComplete(() => releaseADone = true),
      );
      await tester.pump(const Duration(milliseconds: 60));
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(1)) break;
      }
      expect(fakePlatform.disposedPlayerIds, contains(1));
      expect(releaseADone, isFalse);

      disposeGateA.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseADone) break;
      }
      expect(releaseADone, isTrue);

      // ② 初始化在途期间触发 dispose()，同样必须等待底层的创建与清理彻底结束
      final createGateB = Completer<void>();
      addTearDown(() {
        if (!createGateB.isCompleted) createGateB.complete();
      });
      fakePlatform.disposeGateBuilder = null;
      fakePlatform.createGateBuilder = (_, ds) {
        if ((ds.uri ?? '').contains('dispose_b.mp4') &&
            !createGateB.isCompleted) {
          return createGateB;
        }
        return null;
      };

      var showB = true;
      late StateSetter rebuildB;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildB = setState;
                    return showB
                        ? VideoPlayerWidget(file: fileB)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final playerB = fakePlatform.createdPlayerIds.last;

      rebuildB(() => showB = false);
      await tester.pump();
      var releaseBDone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileB.path])
            .whenComplete(() => releaseBDone = true),
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(releaseBDone, isFalse);

      createGateB.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseBDone && fakePlatform.disposedPlayerIds.contains(playerB)) {
          break;
        }
      }
      expect(releaseBDone, isTrue);
      expect(fakePlatform.disposedPlayerIds, contains(playerB));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'VideoPlayerWidget 全屏态导航失活与并发 dispose 不双重 pause，且 pause 抛错不泄漏异步异常',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_no_dbl_pause_');
        videoFile = File(p.join(tempDir.path, 'no_dbl_pause.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      Future<int> mountAndEnterPlayingFullscreen() async {
        final playerKey = GlobalKey<VideoPlayerWidgetState>();
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 640,
                  height: 360,
                  child: VideoPlayerWidget(key: playerKey, file: videoFile),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byType(Chewie).evaluate().isNotEmpty) break;
        }
        final pid = fakePlatform.createdPlayerIds.last;
        await mouse
            .moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.byIcon(Icons.fullscreen));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

        playerKey.currentState!.togglePlayPause();
        await tester.pump(const Duration(milliseconds: 50));
        return pid;
      }

      // 1) 连根销毁 Navigator 与播放器并发触发 releaseLocalPaths 时只调用 1 次 pause
      final p1 = await mountAndEnterPlayingFullscreen();
      final p1PausesBeforeDispose = fakePlatform.pauseCountByPlayer[p1] ?? 0;
      await tester.pumpWidget(const SizedBox.shrink());
      unawaited(MediaHandleService.releaseLocalPaths([videoFile.path]));
      await tester.pump();
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (fakePlatform.disposedPlayerIds.contains(p1)) break;
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        (fakePlatform.pauseCountByPlayer[p1] ?? 0) - p1PausesBeforeDispose,
        1,
      );
      expect(fakePlatform.disposedPlayerIds, contains(p1));
      expect(tester.takeException(), isNull);

      // 2) pause() 异步抛错时同样只调 1 次且不泄露未捕获异常
      final p2 = await mountAndEnterPlayingFullscreen();
      final p2PausesBeforeDispose = fakePlatform.pauseCountByPlayer[p2] ?? 0;
      fakePlatform.pauseErrorBuilder =
          (_) => StateError('simulated pause error');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (fakePlatform.disposedPlayerIds.contains(p2)) break;
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        (fakePlatform.pauseCountByPlayer[p2] ?? 0) - p2PausesBeforeDispose,
        1,
      );
      expect(fakePlatform.disposedPlayerIds, contains(p2));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'VideoPlayerWidget 切视频 fileA->fileB 正在异步销毁 fileA 期间卸载宿主，releaseLocalPaths 仍等待旧句柄释放',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_vid_switch_unmount_');
        fileA = File(p.join(tempDir.path, 'switch_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'switch_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final disposeGateA = Completer<void>();
      addTearDown(() {
        if (!disposeGateA.isCompleted) disposeGateA.complete();
      });
      fakePlatform.disposeGateBuilder = (playerId) =>
          playerId == 1 && !disposeGateA.isCompleted ? disposeGateA : null;

      File? activeFile = fileA;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return activeFile != null
                        ? VideoPlayerWidget(file: activeFile!)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      expect(fakePlatform.createdPlayerIds, equals([1]));

      // 先切换至 fileB 触发旧句柄 fileA 异步释放，推进到 dispose(1) 挂起后卸载宿主
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (fakePlatform.disposedPlayerIds.contains(1)) break;
      }
      expect(fakePlatform.disposedPlayerIds, contains(1));
      expect(disposeGateA.isCompleted, isFalse);

      rebuildHost(() => activeFile = null);
      await tester.pump();

      var releaseADone = false;
      unawaited(
        MediaHandleService.releaseLocalPaths([fileA.path])
            .whenComplete(() => releaseADone = true),
      );
      await tester.pump(const Duration(milliseconds: 60));
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(releaseADone, isFalse);

      disposeGateA.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (releaseADone) break;
      }
      expect(releaseADone, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('移动端平台进入全屏且路由使用独立 PlayerNotifier，宿主卸载后触发定时器与点击不抛销毁异常',
        (tester) async {
      final prevTargetPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(
        () => debugDefaultTargetPlatformOverride = prevTargetPlatform,
      );

      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_mobile_fs_');
        videoFile = File(p.join(tempDir.path, 'mobile_fs.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 450));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var showVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(file: videoFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byIcon(Icons.fullscreen_exit), findsAtLeastNWidgets(1));

      // 校验宿主 Chewie 与全屏路由各持有独立 PlayerNotifier 实例
      final controlsEls = find
          .byType(InstantHideDesktopVideoControls, skipOffstage: false)
          .evaluate()
          .toList();
      expect(controlsEls.length, 2);
      final notifier0 = provider.Provider.of<PlayerNotifier>(
        controlsEls[0],
        listen: false,
      );
      final notifier1 = provider.Provider.of<PlayerNotifier>(
        controlsEls[1],
        listen: false,
      );
      expect(identical(notifier0, notifier1), isFalse);

      // 卸载宿主销毁原 ChewieState 后触发 200ms/300ms 控制栏定时器与点击交互
      rebuildHost(() => showVideo = false);
      await tester.pump();
      await tester.tapAt(const Offset(640, 360));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tapAt(const Offset(640, 360));
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (!navKey.currentState!.canPop()) break;
      }
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'InstantHideDesktopVideoControls 拖拽进度条未松手时宿主失活立即卸载交互子树，松手不调 play/seekTo',
        (tester) async {
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_drag_unmount_');
        videoFile = File(p.join(tempDir.path, 'drag_unmount.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
      });

      final vc = VideoPlayerController.file(videoFile);
      await tester.runAsync(() => vc.initialize());
      final pid = fakePlatform.createdPlayerIds.single;
      final cc = ChewieController(
        videoPlayerController: vc,
        autoPlay: false,
        showControlsOnInitialize: true,
      );
      final notifier = PlayerNotifier.init();

      var cleaned = false;
      Future<void> cleanup() async {
        if (cleaned) return;
        cleaned = true;
        cc.dispose();
        await vc.dispose();
        notifier.dispose();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }

      addTearDown(() async {
        await tester.runAsync(cleanup);
      });

      var hostActive = true;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: provider.ChangeNotifierProvider<PlayerNotifier>.value(
              value: notifier,
              child: ChewieControllerProvider(
                controller: cc,
                child: SizedBox(
                  width: 640,
                  height: 360,
                  child: StatefulBuilder(
                    builder: (_, setState) {
                      rebuildHost = setState;
                      return InstantHideDesktopVideoControls(
                        isHostActive: () => hostActive,
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(MaterialVideoProgressBar)),
      );
      await tester.pump();
      await gesture.moveBy(const Offset(24, 0));
      await tester.pump();

      final playsBeforeInactive = fakePlatform.playCountByPlayer[pid] ?? 0;
      final seeksBeforeInactive = fakePlatform.seekCountByPlayer[pid] ?? 0;

      // 拖拽未松手时宿主失活，立即卸载交互子树
      rebuildHost(() => hostActive = false);
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsNothing);

      await gesture.moveBy(const Offset(16, 0));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 350));

      expect(fakePlatform.playCountByPlayer[pid] ?? 0, playsBeforeInactive);
      expect(fakePlatform.seekCountByPlayer[pid] ?? 0, seeksBeforeInactive);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(cleanup);
    });

    testWidgets(
        'RadarMiniMap 传入 164x164 外框时内部点位与准星中心对齐内框 (80, 80) 消除 (+2, +2) 偏移',
        (tester) async {
      const centerGrenade = OverlayGrenadeItem(
        id: 77,
        title: '中心点烟',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [],
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: RadarMiniMap(
                width: 164,
                height: 164,
                mapAssetPath: '',
                currentGrenade: centerGrenade,
                allGrenades: [centerGrenade],
                crosshairX: 0.5,
                crosshairY: 0.5,
                isSnapped: false,
                zoomLevel: 1.0,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final radarFinder = find.byType(RadarMiniMap);
      final outerCenter = tester.getCenter(radarFinder);
      final crosshairFinder = find.descendant(
        of: radarFinder,
        matching: find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is RadarCrosshairPainter,
        ),
      );
      expect(crosshairFinder, findsOneWidget);
      expect(tester.getSize(crosshairFinder), const Size(160, 160));
      expect(
          tester.getCenter(crosshairFinder).dx, closeTo(outerCenter.dx, 0.01));
      expect(
          tester.getCenter(crosshairFinder).dy, closeTo(outerCenter.dy, 0.01));

      final markerPositioned = find.descendant(
        of: radarFinder,
        matching: find.byType(Positioned),
      );
      expect(markerPositioned, findsOneWidget);
      final markerCenter = tester.getCenter(markerPositioned);
      expect(markerCenter.dx, closeTo(outerCenter.dx, 0.01));
      expect(markerCenter.dy, closeTo(outerCenter.dy, 0.01));
      expect(tester.takeException(), isNull);
    });
  });

  group('第十三轮视频播放控件失活卸载与弹窗联动回归', () {
    testWidgets(
        'VideoPlayerWidget 全屏退场等待期切视频或释放句柄，以及 hostActiveListenable 失活均立即卸载进度条',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_fs_exit_');
        fileA = File(p.join(tempDir.path, 'video_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        fileB = File(p.join(tempDir.path, 'video_b.mp4'))
          ..writeAsBytesSync(const [5, 6, 7, 8]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      // 1) 通过 VideoPlayerWidget 进入全屏并触发退场等待期，随即切视频与释放句柄
      var showPlayer = true;
      var activeFile = fileA;
      late StateSetter rebuildHost;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showPlayer
                        ? VideoPlayerWidget(file: activeFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );

      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      final pidA = fakePlatform.createdPlayerIds.single;

      // 进入全屏并等待全屏路由转场稳定
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 开始退出全屏但停留在退场动画异步等待期内
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final playsBeforeSwitch = fakePlatform.playCountByPlayer[pidA] ?? 0;
      final seeksBeforeSwitch = fakePlatform.seekCountByPlayer[pidA] ?? 0;

      // 全屏退场等待期间切至 fileB，立即通过 hostActiveListenable 卸载所有进度条
      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      await tester.pump();
      expect(
        find.byType(MaterialVideoProgressBar, skipOffstage: false),
        findsNothing,
      );

      // 等待退场与旧控制器销毁完毕并完成 fileB 初始化
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (fakePlatform.disposedPlayerIds.contains(pidA) &&
            find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) {
          break;
        }
      }
      expect(fakePlatform.disposedPlayerIds, contains(pidA));
      expect(fakePlatform.playCountByPlayer[pidA] ?? 0, playsBeforeSwitch);
      expect(fakePlatform.seekCountByPlayer[pidA] ?? 0, seeksBeforeSwitch);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);
      final pidB = fakePlatform.createdPlayerIds.last;
      expect(pidB, isNot(pidA));

      // fileB 同样进入全屏退场异步等待期并调用 MediaHandleService.releaseLocalPaths 释放句柄
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final playsBeforeRelease = fakePlatform.playCountByPlayer[pidB] ?? 0;
      final seeksBeforeRelease = fakePlatform.seekCountByPlayer[pidB] ?? 0;
      var releaseDone = false;
      final releaseFuture =
          MediaHandleService.releaseLocalPaths([fileB.path]).whenComplete(() {
        releaseDone = true;
      });
      await tester.pump();
      await tester.pump();
      expect(
        find.byType(MaterialVideoProgressBar, skipOffstage: false),
        findsNothing,
      );
      for (var i = 0; i < 40 && !releaseDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await releaseFuture;
      expect(fakePlatform.disposedPlayerIds, contains(pidB));
      expect(fakePlatform.playCountByPlayer[pidB] ?? 0, playsBeforeRelease);
      expect(fakePlatform.seekCountByPlayer[pidB] ?? 0, seeksBeforeRelease);

      rebuildHost(() => showPlayer = false);
      await tester.pump();

      // 2) 直接验证 InstantHideDesktopVideoControls 仅靠 hostActiveListenable 失活即重建卸载
      final vc = VideoPlayerController.file(fileA);
      await tester.runAsync(() => vc.initialize());
      final pidDirect = fakePlatform.createdPlayerIds.last;
      final cc = ChewieController(
        videoPlayerController: vc,
        autoPlay: false,
        showControlsOnInitialize: true,
      );
      final playerNotifier = PlayerNotifier.init();
      final hostActiveNotifier = ValueNotifier<bool>(true);
      addTearDown(() async {
        hostActiveNotifier.dispose();
        await tester.runAsync(() async {
          cc.dispose();
          await vc.dispose();
          playerNotifier.dispose();
        });
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: provider.ChangeNotifierProvider<PlayerNotifier>.value(
              value: playerNotifier,
              child: ChewieControllerProvider(
                controller: cc,
                child: SizedBox(
                  width: 640,
                  height: 360,
                  child: InstantHideDesktopVideoControls(
                    hostActiveListenable: hostActiveNotifier,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsOneWidget);

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(MaterialVideoProgressBar)),
      );
      await tester.pump();
      await gesture.moveBy(const Offset(24, 0));
      await tester.pump();

      final playsBeforeInactive =
          fakePlatform.playCountByPlayer[pidDirect] ?? 0;
      final seeksBeforeInactive =
          fakePlatform.seekCountByPlayer[pidDirect] ?? 0;
      hostActiveNotifier.value = false;
      await tester.pump();
      expect(find.byType(MaterialVideoProgressBar), findsNothing);

      await gesture.moveBy(const Offset(20, 0));
      await gesture.up();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 500));

      expect(
        fakePlatform.playCountByPlayer[pidDirect] ?? 0,
        playsBeforeInactive,
      );
      expect(
        fakePlatform.seekCountByPlayer[pidDirect] ?? 0,
        seeksBeforeInactive,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('内嵌播放打开选项与倍速弹窗期间切视频/释放句柄/卸载均自动关弹窗，移动端并发销毁无异常', (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File fileA;
      late File fileB;
      late File fileC;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_opt_routes_');
        fileA = File(p.join(tempDir.path, 'opt_a.mp4'))
          ..writeAsBytesSync(const [1, 2, 3]);
        fileB = File(p.join(tempDir.path, 'opt_b.mp4'))
          ..writeAsBytesSync(const [4, 5, 6]);
        fileC = File(p.join(tempDir.path, 'opt_c.mp4'))
          ..writeAsBytesSync(const [7, 8, 9]);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      var showVideo = true;
      var activeFile = fileA;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(file: activeFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );

      Future<void> waitForSettingsIcon() async {
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byIcon(Icons.settings).evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 250));
      }

      // 1) 桌面端打开 OptionsDialog 期间切视频，自动弹出选项弹窗无僵尸路由
      await waitForSettingsIcon();
      await tester.tap(find.byIcon(Icons.settings));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(OptionsDialog), findsOneWidget);
      expect(navKey.currentState!.canPop(), isTrue);

      rebuildHost(() => activeFile = fileB);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(OptionsDialog), findsNothing);
      expect(navKey.currentState!.canPop(), isFalse);

      // 2) 桌面端打开 PlaybackSpeedDialog 期间释放文件句柄，自动弹出倍速弹窗
      await waitForSettingsIcon();
      await tester.tap(find.byIcon(Icons.settings));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Playback speed'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaybackSpeedDialog), findsOneWidget);

      var releaseDone = false;
      final releaseFuture =
          MediaHandleService.releaseLocalPaths([fileB.path]).whenComplete(() {
        releaseDone = true;
      });
      for (var i = 0; i < 40 && !releaseDone; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await releaseFuture;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PlaybackSpeedDialog), findsNothing);
      expect(navKey.currentState!.canPop(), isFalse);

      // 3) 桌面端打开 OptionsDialog 期间卸载宿主，延迟微任务清理选项弹窗无异常
      rebuildHost(() => activeFile = fileC);
      await tester.pump();
      await waitForSettingsIcon();
      await tester.tap(find.byIcon(Icons.settings));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(OptionsDialog), findsOneWidget);

      rebuildHost(() => showVideo = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(OptionsDialog), findsNothing);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(tester.takeException(), isNull);

      // 4) 移动端平台仿真下打开选项倍速弹窗并执行关闭弹窗与宿主并发销毁
      final prevTargetPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(
        () => debugDefaultTargetPlatformOverride = prevTargetPlatform,
      );

      final mobileVc = VideoPlayerController.file(fileA);
      await tester.runAsync(() => mobileVc.initialize());
      var showMobileChewie = true;
      var mobileDisposed = false;
      late ChewieController mobileCc;
      mobileCc = ChewieController(
        videoPlayerController: mobileVc,
        autoPlay: true,
        customControls: const MaterialControls(),
        optionsBuilder: (ctx, _) async {
          await showModalBottomSheet<double>(
            context: ctx,
            isScrollControlled: true,
            useRootNavigator: mobileCc.useRootNavigator,
            builder: (_) => PlaybackSpeedDialog(
              speeds: mobileCc.playbackSpeeds,
              selected: mobileVc.value.playbackSpeed,
            ),
          );
          if (mobileDisposed) {
            await Completer<void>().future;
          }
        },
      );
      addTearDown(() async {
        await tester.runAsync(() async {
          mobileCc.dispose();
          await mobileVc.dispose();
        });
      });

      late StateSetter rebuildMobileHost;
      final mobileNavKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: mobileNavKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildMobileHost = setState;
                    return showMobileChewie
                        ? Chewie(controller: mobileCc)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // 点击播放画面唤出控制栏再打开移动端选项菜单，打开期间并发卸载宿主与关弹窗
      await tester.tap(find.byType(MaterialControls));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaybackSpeedDialog), findsOneWidget);

      mobileDisposed = true;
      rebuildMobileHost(() => showMobileChewie = false);
      mobileNavKey.currentState!.pop(1.5);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));

      expect(find.byType(PlaybackSpeedDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第十四轮界面回退、移动端倍速与 SettingsService 实时同步回归', () {
    testWidgets('LiquidGlassNavigationBar 着色器加载失败时回退高斯模糊正常渲染且无 ErrorWidget',
        (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        final key = const StringCodec().decodeMessage(message);
        if (key == 'shaders/liquid_glass.frag') {
          return null;
        }
        return null;
      });
      addTearDown(
          () => messenger.setMockMessageHandler('flutter/assets', null));

      var selected = 1;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            bottomNavigationBar: StatefulBuilder(
              builder: (_, setState) => LiquidGlassNavigationBar(
                selectedIndex: selected,
                onDestinationSelected: (idx) => setState(() => selected = idx),
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.byType(BackdropFilter), findsAtLeastNWidgets(1));
      expect(find.text('地图库'), findsOneWidget);
      expect(find.text('传输'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);

      await tester.tap(find.text('地图库'));
      await tester.pumpAndSettle();
      expect(selected, 0);
    });

    testWidgets(
        'TargetPlatform.iOS 下真实 VideoPlayerWidget 渲染 MaterialControls 并通过 _showMobileOptionsSheet 调节倍速与安全退场',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevIsDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = false;
      final prevTargetPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_vid_ios_mat_');
        videoFile = File(p.join(tempDir.path, 'ios_mat.mp4'))
          ..writeAsBytesSync(const [1, 2, 3]);
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await tester.runAsync(() async {
          await fakePlatform.closeAll();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
        VideoPlayerPlatform.instance = prevPlatform;
        debugDefaultTargetPlatformOverride = prevTargetPlatform;
        SettingsService.debugIsDesktopOverride = prevIsDesktopOverride;
      });

      var showVideo = true;
      late StateSetter rebuildHost;
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 640,
                height: 360,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuildHost = setState;
                    return showVideo
                        ? VideoPlayerWidget(file: videoFile)
                        : const SizedBox.shrink();
                  },
                ),
              ),
            ),
          ),
        ),
      );

      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byType(MaterialControls).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 250));

      // iOS 移动端分支下真实渲染 MaterialControls，禁用 CupertinoControls 与桌面控制栏
      expect(find.byType(MaterialControls), findsOneWidget);
      expect(find.byType(CupertinoControls), findsNothing);
      expect(find.byType(InstantHideDesktopVideoControls), findsNothing);
      final chewieWidget = tester.widget<Chewie>(find.byType(Chewie));
      expect(chewieWidget.controller.allowPlaybackSpeedChanging, isFalse);
      expect(chewieWidget.controller.optionsBuilder, isNotNull);

      // 唤出控制条并通过 Icons.more_vert 走通 _showMobileOptionsSheet 选择 1.5 倍速
      await tester.tap(find.byType(MaterialControls));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaybackSpeedDialog), findsOneWidget);

      await tester.tap(find.text('1.5'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaybackSpeedDialog), findsNothing);
      expect(
        chewieWidget.controller.videoPlayerController.value.playbackSpeed,
        1.5,
      );

      // 等控制栏自动隐藏后再次打开倍速表单，随后卸载宿主验证弹窗自动安全关闭且无残留 Timer
      await tester.pump(const Duration(seconds: 4));
      await tester.tap(find.byType(MaterialControls));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaybackSpeedDialog), findsOneWidget);
      expect(navKey.currentState!.canPop(), isTrue);

      rebuildHost(() => showVideo = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(seconds: 4));

      expect(find.byType(VideoPlayerWidget), findsNothing);
      expect(find.byType(PlaybackSpeedDialog), findsNothing);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(tester.takeException(), isNull);
    });

    test('SettingsService 作为 Listenable 在配置变更与 reload 时通知监听且支持回调内安全解绑',
        () async {
      SharedPreferences.setMockInitialValues({});
      final rootDir =
          await Directory.systemTemp.createTemp('gh_settings_listenable_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootDir.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await rootDir.exists()) {
          await rootDir.delete(recursive: true);
        }
      });

      final service = SettingsService();
      var notifyCount = 0;
      void counterListener() => notifyCount++;
      late VoidCallback selfRemoving;
      var selfRemoveCount = 0;
      selfRemoving = () {
        selfRemoveCount++;
        service.removeListener(selfRemoving);
      };

      service.addListener(counterListener);
      service.addListener(selfRemoving);
      expect(service, isA<Listenable>());

      await service.init();
      expect(notifyCount, 1);
      expect(selfRemoveCount, 1);

      await service.setOverlayNavSpeed(5);
      expect(notifyCount, 2);

      await service.setOverlayOpacity(0.65);
      expect(notifyCount, 3);

      await service.saveHotkey(
        HotkeyAction.toggleOverlay,
        HotkeyConfig(
          key: LogicalKeyboardKey.keyK,
          modifiers: {LogicalKeyboardKey.control},
        ),
      );
      expect(notifyCount, 4);

      await service.resetHotkeys();
      expect(notifyCount, 5);

      await service.setCustomDataPath(rootDir.path);
      expect(notifyCount, 6);

      await service.reload();
      expect(notifyCount, 7);

      service.removeListener(counterListener);
      await service.setOverlayNavSpeed(2);
      expect(notifyCount, 7);
      expect(selfRemoveCount, 1);
    });

    testWidgets('SettingsScreen 外部修改设置实时同步更新界面，切换实例解绑旧监听且 dispose 后不抛异常',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory rootA;
      late Directory rootB;
      late Isar isar;
      await tester.runAsync(() async {
        rootA = await Directory.systemTemp.createTemp('gh_settings_sync_a_');
        rootB = await Directory.systemTemp.createTemp('gh_settings_sync_b_');
        isar = await _openTestIsar(rootA, 'settings_sync');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      var activeRoot = rootA.path;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => activeRoot);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() async {
          await isar.close(deleteFromDisk: true);
          if (await rootA.exists()) await rootA.delete(recursive: true);
          if (await rootB.exists()) await rootB.delete(recursive: true);
        });
      });

      final serviceA = SettingsService();
      final serviceB = SettingsService();
      await tester.runAsync(() async {
        await serviceA.init();
        activeRoot = rootB.path;
        await serviceB.init();
        await serviceB.setOverlayNavSpeed(2);
      });

      SettingsService? currentService = serviceA;
      var showScreen = true;
      late StateSetter rebuildHost;
      Future<void> flushSettingsIo() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return showScreen
                    ? SettingsScreen(
                        settingsService: currentService,
                        isActiveTab: true,
                      )
                    : const Scaffold(body: Text('已卸载'));
              },
            ),
          ),
        ),
      );
      await flushSettingsIo();
      await tester.pumpAndSettle();

      await tester.tap(find.text('快捷键与悬浮窗'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(find.text('3 档'), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);

      // 外部修改 serviceA，已打开的 SettingsScreen 立即同步更新 UI
      await tester.runAsync(() async {
        await serviceA.setOverlayNavSpeed(5);
        await serviceA.setOverlayOpacity(0.5);
      });
      await tester.pump();
      expect(find.text('5 档'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);

      // 切换实例为 serviceB 后，改写旧 serviceA 不应再影响界面，改写 serviceB 应立即同步
      rebuildHost(() => currentService = serviceB);
      await flushSettingsIo();
      await tester.pumpAndSettle();
      expect(find.text('2 档'), findsOneWidget);

      await tester.runAsync(() => serviceA.setOverlayNavSpeed(1));
      await tester.pump();
      expect(find.text('2 档'), findsOneWidget);

      await tester.runAsync(() => serviceB.setOverlayNavSpeed(4));
      await tester.pump();
      expect(find.text('4 档'), findsOneWidget);

      // dispose 解绑监听后再外部修改 serviceB，不得抛 setState after dispose
      rebuildHost(() => showScreen = false);
      await tester.pumpAndSettle();
      await tester.runAsync(() => serviceB.setOverlayNavSpeed(1));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('第十五轮 SettingsScreen 路径补全同步与桌面视频外部暂停恢复回归', () {
    testWidgets(
        'SettingsScreen 在外部路径切换与 didUpdateWidget 更新时同步视觉 Provider 并补齐默认数据路径',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final prevDesktopOverride = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      addTearDown(() {
        SettingsService.debugIsDesktopOverride = prevDesktopOverride;
      });

      late Directory rootA;
      late Directory rootB;
      late Isar isar;
      await tester.runAsync(() async {
        rootA = await Directory.systemTemp.createTemp('gh_ui_path_a_');
        rootB = await Directory.systemTemp.createTemp('gh_ui_path_b_');
        isar = await _openTestIsar(rootA, 'ui_path_sync');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => rootA.path);
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() async {
          if (isar.isOpen) await isar.close(deleteFromDisk: true);
          if (await rootA.exists()) await rootA.delete(recursive: true);
          if (await rootB.exists()) await rootB.delete(recursive: true);
        });
      });

      final serviceA = SettingsService();
      final serviceB = SettingsService();
      await tester.runAsync(() async {
        await serviceA.init();
        await serviceB.init();
        await serviceB.setThemeMode(1);
        await serviceB.setMapLineColor(0xFF00BCD4);
        await serviceB.setCustomDataPath(rootB.path);
      });

      var currentService = serviceA;
      late StateSetter rebuildHost;
      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: StatefulBuilder(
              builder: (_, setState) {
                rebuildHost = setState;
                return SettingsScreen(
                  settingsService: currentService,
                  isActiveTab: true,
                );
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 切换 settingsService 到 serviceB 后立即同步主题/线条颜色 Provider 并显示新数据目录
      rebuildHost(() => currentService = serviceB);
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(container.read(themeModeProvider), 1);
      expect(container.read(mapLineColorProvider), 0xFF00BCD4);

      await tester.tap(find.text('数据管理'));
      await tester.pumpAndSettle();
      expect(find.text(rootB.path), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets(
        'InstantHideDesktopVideoControls 在播放自动隐藏后由外部调用 pause() 时立即恢复显示控制栏',
        (tester) async {
      final videoController = _FakeVideoPlayerController();
      final chewieController = ChewieController(
        videoPlayerController: videoController,
        autoInitialize: false,
        autoPlay: false,
        showControlsOnInitialize: true,
        hideControlsTimer: const Duration(seconds: 2),
        customControls: const InstantHideDesktopVideoControls(),
      );
      addTearDown(() async {
        chewieController.dispose();
        await videoController.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: Chewie(controller: chewieController),
            ),
          ),
        ),
      );
      await tester.pump();

      double bottomBarOpacity() {
        final bottomBar = find.byType(DesktopVideoBottomBar);
        final animated = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: bottomBar,
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        return animated.opacity;
      }

      await videoController.play();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(bottomBarOpacity(), 0.0);
      expect(
        tester.widget<CenterPlayButton>(find.byType(CenterPlayButton)).show,
        isFalse,
      );

      // 模拟热键/切步直接调用 videoController.pause() 暂停，桌面控制栏与中心按钮均恢复显示
      await videoController.pause();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(bottomBarOpacity(), 1.0);
      expect(
        tester.widget<CenterPlayButton>(find.byType(CenterPlayButton)).show,
        isTrue,
      );
    });
  });
}

class _FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _nextId = 1;
  final Map<int, StreamController<VideoEvent>> _streams = {};
  final List<int> createdPlayerIds = [];
  final List<int> disposedPlayerIds = [];
  final Map<int, int> pauseCountByPlayer = {};
  final Map<int, int> playCountByPlayer = {};
  final Map<int, int> seekCountByPlayer = {};
  Object? Function(int playerId)? pauseErrorBuilder;
  Completer<void>? Function(int playerId)? disposeGateBuilder;
  Completer<void>? Function(int playerId, DataSource dataSource)?
      createGateBuilder;

  Future<void> closeAll() async {
    for (final ctrl in _streams.values) {
      if (!ctrl.isClosed) {
        await ctrl.close();
      }
    }
    _streams.clear();
  }

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int playerId) async {
    disposedPlayerIds.add(playerId);
    final gate = disposeGateBuilder?.call(playerId);
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    final ctrl = _streams.remove(playerId);
    if (ctrl != null && !ctrl.isClosed) {
      await ctrl.close();
    }
  }

  @override
  Future<int?> create(DataSource dataSource) async {
    final id = _nextId++;
    final ctrl = StreamController<VideoEvent>();
    _streams[id] = ctrl;
    createdPlayerIds.add(id);
    final gate = createGateBuilder?.call(id, dataSource);
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    if (!ctrl.isClosed && _streams[id] == ctrl) {
      ctrl.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(seconds: 12),
          size: const Size(640, 360),
        ),
      );
    }
    return id;
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) =>
      create(options.dataSource);

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    return _streams[playerId]?.stream ?? const Stream<VideoEvent>.empty();
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    playCountByPlayer[playerId] = (playCountByPlayer[playerId] ?? 0) + 1;
    final ctrl = _streams[playerId];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(
        VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate,
          isPlaying: true,
        ),
      );
    }
  }

  @override
  Future<void> pause(int playerId) async {
    pauseCountByPlayer[playerId] = (pauseCountByPlayer[playerId] ?? 0) + 1;
    final err = pauseErrorBuilder?.call(playerId);
    if (err != null) {
      throw err;
    }
    final ctrl = _streams[playerId];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(
        VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate,
          isPlaying: false,
        ),
      );
    }
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seekCountByPlayer[playerId] = (seekCountByPlayer[playerId] ?? 0) + 1;
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Widget buildView(int playerId) => const SizedBox.shrink();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.shrink();
}

class _NullErrorDescController extends _FakeVideoPlayerController {
  @override
  VideoPlayerValue get value => const _NullErrorDescValue();
}

class _NullErrorDescValue extends VideoPlayerValue {
  const _NullErrorDescValue()
      : super(
          duration: const Duration(seconds: 10),
          isInitialized: true,
          errorDescription: null,
        );

  @override
  bool get hasError => true;

  @override
  String? get errorDescription => null;
}
