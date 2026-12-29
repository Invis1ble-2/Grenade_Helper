import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:chewie/chewie.dart';
// ignore: implementation_imports
import 'package:chewie/src/center_play_button.dart';
// ignore: implementation_imports
import 'package:chewie/src/material/widgets/options_dialog.dart';
// ignore: implementation_imports
import 'package:chewie/src/material/widgets/playback_speed_dialog.dart';
// ignore: implementation_imports
import 'package:chewie/src/notifiers/index.dart' show PlayerNotifier;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/main.dart'
    show globalOverlayServer, globalWindowService;
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/cloud_package.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/screens/overlay/overlay_footer.dart';
import 'package:grenade_helper/screens/overlay/overlay_radar_and_prompts.dart';
import 'package:grenade_helper/screens/overlay/overlay_title_bar.dart';
import 'package:grenade_helper/screens/home/home_map_cards.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/providers.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_dialogs.dart'
    as detail_dialogs;
import 'package:grenade_helper/screens/grenade_detail/detail_media_helpers.dart';
import 'package:grenade_helper/screens/grenade_detail/detail_step_widgets.dart';
import 'package:grenade_helper/screens/grenade_detail/video_player_widget.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_receive_sections.dart';
import 'package:grenade_helper/screens/lan_sync/lan_sync_send_sections.dart';
import 'package:grenade_helper/screens/map/map_clustering.dart';
import 'package:grenade_helper/screens/map/map_favorites_and_tags_sheets.dart'
    as map_sheets;
import 'package:grenade_helper/screens/map/map_impact_dialogs.dart';
import 'package:grenade_helper/screens/map/map_providers.dart';
import 'package:grenade_helper/screens/app_shell.dart';
import 'package:grenade_helper/screens/area_manager_screen.dart';
import 'package:grenade_helper/screens/cloud_packages_screen.dart';
import 'package:grenade_helper/screens/data_transfer_hub_screen.dart';
import 'package:grenade_helper/screens/export_select/export_bottom_action_bar.dart';
import 'package:grenade_helper/screens/export_select/export_select_views.dart';
import 'package:grenade_helper/screens/export_select_screen.dart';
import 'package:grenade_helper/screens/grenade_detail_screen.dart'
    show GrenadeDetailScreen;
import 'package:grenade_helper/screens/grenade_preview_screen.dart';
import 'package:grenade_helper/screens/grenade_select_delete_screen.dart';
import 'package:grenade_helper/screens/import_history_detail_screen.dart';
import 'package:grenade_helper/screens/import_preview/import_conflict_dialogs.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_items.dart';
import 'package:grenade_helper/screens/import_preview/import_preview_map_selection_view.dart';
import 'package:grenade_helper/screens/import_preview_screen.dart';
import 'package:grenade_helper/screens/import_screen.dart';
import 'package:grenade_helper/screens/lan_sync_screen.dart';
import 'package:grenade_helper/screens/settings/hotkey_editor_dialog.dart';
import 'package:grenade_helper/screens/settings/settings_data_dialogs.dart';
import 'package:grenade_helper/screens/settings/settings_sections.dart';
import 'package:grenade_helper/screens/settings_screen.dart';
import 'package:grenade_helper/screens/share_screen.dart';
import 'package:grenade_helper/screens/shell/liquid_glass_navigation_bar.dart';
import 'package:grenade_helper/screens/tag_manager/tag_manager_dialogs.dart';
import 'package:grenade_helper/screens/tag_manager_screen.dart';
import 'package:grenade_helper/services/cloud_package_service.dart';
import 'package:grenade_helper/services/data/data_package_models.dart';
import 'package:grenade_helper/services/data/data_sync_and_media_models.dart';
import 'package:grenade_helper/services/data/package_archive_codec.dart';
import 'package:grenade_helper/services/data_service.dart';
import 'package:grenade_helper/services/favorite_folder_service.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_local_store.dart';
import 'package:grenade_helper/services/lan_sync/lan_sync_receive_controller.dart';
import 'package:grenade_helper/services/map_management_service.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/tag_service.dart';
import 'package:grenade_helper/services/update_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:grenade_helper/theme/app_design_system.dart';
import 'package:grenade_helper/widgets/color_picker_widget.dart';
import 'package:grenade_helper/widgets/grenade_tag_editor.dart';
import 'package:grenade_helper/widgets/instant_hide_desktop_video_controls.dart';
import 'package:grenade_helper/widgets/joystick/joystick_pad.dart';
import 'package:grenade_helper/widgets/joystick_widget.dart';
import 'package:grenade_helper/widgets/map_icon.dart';
import 'package:grenade_helper/widgets/path_image_provider.dart';
import 'package:grenade_helper/widgets/radar/radar_overlays.dart'
    show RadarCrosshairPainter;
import 'package:grenade_helper/widgets/radar_mini_map.dart';
import 'package:grenade_helper/widgets/selectable_grenade_list_item.dart';
import 'package:grenade_helper/widgets/video_controls/desktop_video_bottom_bar.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:pro_image_editor/pro_image_editor.dart';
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

  group('UI-07 设置页批量清理弹窗并发防重入回归', () {
    testWidgets(
        'SettingsScreen 连点清空地图道具与删除自定义地图及直接并发调用 SettingsDataActions 均只弹出单个确认框',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_ui07_settings_');
        isar = await _openTestIsar(tempDir, 'ui07_settings');
        final map = GameMap(name: 'CustomCache', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final grenade = Grenade(
          title: 'UI07测试道具',
          type: GrenadeType.smoke,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putSync(grenade);
          grenade.layer.value = layer;
          grenade.layer.saveSync();
          layer.grenades.add(grenade);
          layer.grenades.saveSync();
        });
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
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
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: SettingsScreen(settingsService: settings, isActiveTab: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('数据管理'));
      await tester.pumpAndSettle();

      Future<void> waitDialogAppeared() async {
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
      }

      // 1) 连点“清空地图道具”仅弹出 1 个确认弹窗，关闭后可再次打开
      await tester.ensureVisible(find.text('清空地图道具'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清空地图道具'));
      await tester.pump();
      await tester.tap(find.text('清空地图道具'));
      await waitDialogAppeared();
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.text('清空地图道具'));
      await waitDialogAppeared();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      // 2) 连点“删除自定义地图”仅弹出 1 个确认弹窗，关闭后可再次打开
      await tester.ensureVisible(find.text('删除自定义地图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除自定义地图'));
      await tester.pump();
      await tester.tap(find.text('删除自定义地图'));
      await waitDialogAppeared();
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.text('删除自定义地图'));
      await waitDialogAppeared();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);

      // 3) 直接并发调用 SettingsDataActions 静态方法同样受上下文锁保护
      late BuildContext directCtx;
      late WidgetRef directRef;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Consumer(
              builder: (ctx, ref, _) {
                directCtx = ctx;
                directRef = ref;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
        ),
      );
      unawaited(
        SettingsDataActions.showDeleteMapGrenadesDialog(
          context: directCtx,
          ref: directRef,
        ),
      );
      unawaited(
        SettingsDataActions.showDeleteMapGrenadesDialog(
          context: directCtx,
          ref: directRef,
        ),
      );
      await waitDialogAppeared();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('第二轮 CORE-R2-02/04 跨 Tab flush 协调与迁移关库钩子回归', () {
    testWidgets('CORE-R2-02: 首页左滑待删期间切至设置页打开删图与清道具弹窗前均先冲刷待删队列', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      late GameMap keepMap;
      late GameMap swipeDelMap1;
      late GameMap swipeDelMap2;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r202_crosstab_');
        isar = await _openTestIsar(tempDir, 'r202_crosstab');
        keepMap = GameMap(name: 'R202KeepCustom', backgroundPath: '');
        swipeDelMap1 = GameMap(name: 'R202SwipeDel1', backgroundPath: '');
        swipeDelMap2 = GameMap(name: 'R202SwipeDel2', backgroundPath: '');
        for (final m in [keepMap, swipeDelMap1, swipeDelMap2]) {
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: '${m.name}_道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(m);
            isar.mapLayers.putSync(layer);
            layer.map.value = m;
            layer.map.saveSync();
            m.layers.add(layer);
            m.layers.saveSync();
            isar.grenades.putSync(grenade);
            grenade.layer.value = layer;
            grenade.layer.saveSync();
            layer.grenades.add(grenade);
            layer.grenades.saveSync();
          });
        }
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.runAsync(() => isar.writeTxn(() async {}));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: AppShell(settingsService: settings),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      Future<void> waitDialogAppeared() async {
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 250));
      }

      // 1) 首页左滑删除 swipeDelMap1 后立即切到设置 Tab，打开「删除自定义地图」弹窗前已冲刷删库
      await tester.drag(
        find.byKey(ValueKey('map-${swipeDelMap1.id}')),
        const Offset(-700, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('已移除「R202SwipeDel1」'), findsOneWidget);
      expect(isar.gameMaps.getSync(swipeDelMap1.id), isNotNull);

      await tester.tap(find.text('设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('数据管理'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.ensureVisible(find.text('删除自定义地图'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('删除自定义地图'));
      await waitDialogAppeared();

      expect(isar.gameMaps.getSync(swipeDelMap1.id), isNull);
      expect(find.text('R202KeepCustom'), findsOneWidget);
      expect(find.text('R202SwipeDel1'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 2) 切回地图库左滑删除 swipeDelMap2 后立即切回设置，打开「清空地图道具」弹窗前同样已冲刷删库
      await tester.tap(find.text('地图库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.drag(
        find.byKey(ValueKey('map-${swipeDelMap2.id}')),
        const Offset(-700, 0),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('已移除「R202SwipeDel2」'), findsOneWidget);

      await tester.tap(find.text('设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.ensureVisible(find.text('清空地图道具'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('清空地图道具'));
      await waitDialogAppeared();

      expect(isar.gameMaps.getSync(swipeDelMap2.id), isNull);
      await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.textContaining('R202KeepCustom'), findsWidgets);
      expect(find.textContaining('R202SwipeDel2'), findsNothing);
      await tester.tap(find.textContaining('R202KeepCustom').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'CORE-R2-04: _switchDataDirectory 迁移期间注册关库钩子阻塞 forceExitApp 并在 finally 注销',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prevDesktop = SettingsService.debugIsDesktopOverride;
      SettingsService.debugIsDesktopOverride = true;
      final prevExternalReleaser = MediaHandleService.externalReleaser;
      addTearDown(() {
        SettingsService.debugIsDesktopOverride = prevDesktop;
        MediaHandleService.externalReleaser = prevExternalReleaser;
        globalWindowService = null;
      });

      late Directory rootDir;
      late Directory docsDir;
      late Directory sourceDir;
      late Isar isar;
      await tester.runAsync(() async {
        rootDir = await Directory.systemTemp.createTemp('gh_r204_migrate_');
        docsDir = Directory(p.join(rootDir.path, 'docs'));
        sourceDir = Directory(p.join(rootDir.path, 'custom_src'));
        await docsDir.create(recursive: true);
        await sourceDir.create(recursive: true);
        await File(p.join(sourceDir.path, 'sample_media.png'))
            .writeAsBytes(_kValid1x1PngBytes, flush: true);
        isar = await _openTestIsar(sourceDir, 'default');
      });

      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => docsDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);

      final settings = SettingsService();
      await tester.runAsync(() async {
        await settings.init();
        await settings.setCustomDataPath(sourceDir.path);
      });
      final defaultPath =
          await tester.runAsync(SettingsService.getDefaultDataPath) ?? '';

      var windowService = WindowService(settings);
      globalWindowService = windowService;

      addTearDown(() async {
        MediaHandleService.externalReleaser = prevExternalReleaser;
        globalWindowService = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await windowService.dispose();
          if (isar.isOpen) await isar.close();
          if (await rootDir.exists()) {
            try {
              await rootDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      // 1) 正常迁移途中触发 forceExitApp，应被临时关库钩子阻塞直到迁移结束
      var closeDbCalls = 0;
      windowService.onCloseDatabase = () async {
        closeDbCalls++;
      };
      final enteredGate = Completer<void>();
      final releaseGate = Completer<void>();
      MediaHandleService.externalReleaser = (_) async {
        if (!enteredGate.isCompleted) enteredGate.complete();
        await releaseGate.future;
      };

      var updatedPath = '';
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => ElevatedButton(
                  onPressed: () => SettingsDataActions.resetToDefaultPath(
                    context: ctx,
                    settingsService: settings,
                    currentDataPath: sourceDir.path,
                    defaultDataPath: defaultPath,
                    onPathUpdated: (path) => updatedPath = path,
                    ref: ref,
                  ),
                  child: const Text('恢复默认路径'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('恢复默认路径'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('立即迁移'));
      await tester.pump();

      for (var i = 0; i < 80 && !enteredGate.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(enteredGate.isCompleted, isTrue);

      var exitDone = false;
      final exitFuture = windowService.forceExitApp().whenComplete(() {
        exitDone = true;
      });
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      expect(closeDbCalls, 0);
      expect(exitDone, isFalse);

      releaseGate.complete();
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (exitDone && find.text('我知道了').evaluate().isNotEmpty) break;
      }
      await tester.runAsync(() => exitFuture);
      expect(closeDbCalls, 1);
      expect(updatedPath, defaultPath);
      expect(
        File(p.join(defaultPath, 'sample_media.png')).existsSync(),
        isTrue,
      );
      expect(File(p.join(defaultPath, 'default.isar')).existsSync(), isTrue);
      await tester.tap(find.text('我知道了'));
      await tester.pumpAndSettle();

      // 2) 迁移失败路径触发 finally 后钩子应完成且注销，不阻塞后续退出
      await tester.runAsync(() async {
        await windowService.dispose();
        await settings.setCustomDataPath(sourceDir.path);
      });
      windowService = WindowService(settings);
      globalWindowService = windowService;
      var failCloseCalls = 0;
      windowService.onCloseDatabase = () async {
        failCloseCalls++;
      };
      MediaHandleService.externalReleaser = (_) async {
        throw StateError('simulated handle release error');
      };
      // 直接释放一次不会阻止 moveData，改由非法目标或只读冲突触发 moveData 抛错
      final badTarget = File(p.join(rootDir.path, 'occupied_target_file'));
      await tester.runAsync(() => badTarget.writeAsString('lock'));

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Consumer(
                builder: (ctx, ref, _) => ElevatedButton(
                  onPressed: () => SettingsDataActions.resetToDefaultPath(
                    context: ctx,
                    settingsService: settings,
                    currentDataPath: sourceDir.path,
                    defaultDataPath: badTarget.path,
                    onPathUpdated: (_) {},
                    ref: ref,
                  ),
                  child: const Text('触发失败迁移'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('触发失败迁移'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('立即迁移'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.textContaining('数据迁移失败').evaluate().isNotEmpty) break;
      }
      expect(find.textContaining('数据迁移失败'), findsOneWidget);
      await tester.runAsync(() => windowService.forceExitApp());
      expect(failCloseCalls, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('R3-CORE-03 导出打包期间交互阻断与 PopScope 保护回归', () {
    testWidgets('ExportSelectScreen 在 _isExporting 期间阻断全选/单选/地图选择、预览跳转与返回',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar isar;
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_r3_core_03_export_');
        isar = await _openTestIsar(
          tempDir,
          'r3_core_03_export_${DateTime.now().microsecondsSinceEpoch}',
        );
        final imgPath = p.join(tempDir.path, 'export_step.png');
        await File(imgPath).writeAsBytes(_kValid1x1PngBytes, flush: true);

        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        final g1 = Grenade(
          title: '导出烟1',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.3,
          yRatio: 0.4,
        );
        final g2 = Grenade(
          title: '导出闪2',
          type: GrenadeType.flash,
          team: TeamType.all,
          xRatio: 0.5,
          yRatio: 0.6,
        );
        final step = GrenadeStep(title: '站位', description: '瞄点', stepIndex: 0);
        final media =
            StepMedia(localPath: imgPath, type: MediaType.image, sortOrder: 0);

        isar.writeTxnSync(() {
          isar.gameMaps.putSync(map);
          isar.mapLayers.putSync(layer);
          layer.map.value = map;
          layer.map.saveSync();
          map.layers.add(layer);
          map.layers.saveSync();
          isar.grenades.putAllSync([g1, g2]);
          g1.layer.value = layer;
          g2.layer.value = layer;
          g1.layer.saveSync();
          g2.layer.saveSync();
          isar.grenadeSteps.putSync(step);
          step.grenade.value = g1;
          step.grenade.saveSync();
          g1.steps.add(step);
          g1.steps.saveSync();
          isar.stepMedias.putSync(media);
          media.step.value = step;
          media.step.saveSync();
          step.medias.add(media);
          step.medias.saveSync();
        });
      });

      Completer<void>? exportEnteredGate;
      Completer<void>? exportReleaseGate;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        final enteredGate = exportEnteredGate;
        final releaseGate = exportReleaseGate;
        if (enteredGate != null &&
            releaseGate != null &&
            !releaseGate.isCompleted) {
          if (!enteredGate.isCompleted) {
            enteredGate.complete();
          }
          await releaseGate.future;
        }
        return tempDir.path;
      });

      addTearDown(() async {
        final releaseGate = exportReleaseGate;
        if (releaseGate != null && !releaseGate.isCompleted) {
          releaseGate.complete();
        }
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(isar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const ExportSelectScreen(mode: 0),
                        ),
                      );
                    },
                    child: const Text('进入导出'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('进入导出'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('选择地图').evaluate().isNotEmpty &&
            find.textContaining('预计导出包体').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ExportSelectScreen), findsOneWidget);
      expect(find.text('选择地图'), findsOneWidget);
      expect(find.textContaining('预计导出包体'), findsOneWidget);

      // 先进入 Mirage 道具列表页验证单道具勾选、全选、预览与返回阻断
      await tester.tap(find.text('Mirage'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('分享 (2 个道具)').evaluate().isNotEmpty &&
            find.text('导出烟1').evaluate().isNotEmpty &&
            find.textContaining('预计导出包体').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.text('导出烟1'), findsOneWidget);
      expect(find.text('全选 (2/2)'), findsOneWidget);
      expect(find.text('共选 2 个'), findsOneWidget);

      exportEnteredGate = Completer<void>();
      exportReleaseGate = Completer<void>();
      await tester.tap(find.text('分享 (2 个道具)'));
      await tester.pump();
      for (var i = 0; i < 60 && !exportEnteredGate.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(exportEnteredGate.isCompleted, isTrue);
      expect(
        find.descendant(
          of: find.byType(ExportBottomActionBar),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );

      // 导出中尝试单选、全选、预览、AppBar返回及系统返回，均应被阻断
      final firstTile = find.byType(ExportGrenadeTile).first;
      await tester.tap(
        find.descendant(of: firstTile, matching: find.byType(Checkbox)),
      );
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(ExportSelectAllBar),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      expect(find.text('全选 (2/2)'), findsOneWidget);
      expect(find.text('共选 2 个'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.visibility).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(GrenadeDetailScreen), findsNothing);

      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump();
      expect(find.text('导出烟1'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(ExportSelectScreen), findsOneWidget);
      expect(find.text('导出烟1'), findsOneWidget);

      // 放行导出并取消桌面文件名弹窗，确认交互恢复正常
      exportReleaseGate.complete();
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('取消').evaluate().isNotEmpty) break;
      }
      if (find.text('取消').evaluate().isNotEmpty) {
        await tester.tap(find.text('取消'));
      }
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('分享 (2 个道具)').evaluate().isNotEmpty) break;
      }
      expect(find.text('分享 (2 个道具)'), findsOneWidget);

      // 导出完成后取消勾选导出烟1，然后返回地图目录页再验证地图全选与目录返回阻断
      await tester.tap(
        find.descendant(of: firstTile, matching: find.byType(Checkbox)),
      );
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('分享 (1 个道具)').evaluate().isNotEmpty &&
            find.textContaining('预计导出包体').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.text('全选 (1/2)'), findsOneWidget);
      expect(find.text('共选 1 个'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump();
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('选择地图').evaluate().isNotEmpty) break;
      }
      expect(find.text('选择地图'), findsOneWidget);
      expect(find.text('已选 1 / 2 个道具'), findsOneWidget);

      exportEnteredGate = Completer<void>();
      exportReleaseGate = Completer<void>();
      await tester.tap(find.text('分享 (1 个道具)'));
      await tester.pump();
      for (var i = 0; i < 60 && !exportEnteredGate.isCompleted; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(exportEnteredGate.isCompleted, isTrue);

      await tester.tap(
        find.descendant(
          of: find.byType(ExportSelectAllBar),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(ExportMapListForGrenadeView),
          matching: find.byType(Checkbox).last,
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Mirage'));
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('选择地图'), findsOneWidget);
      expect(find.text('已选 1 / 2 个道具'), findsOneWidget);

      exportReleaseGate.complete();
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('取消').evaluate().isNotEmpty) break;
      }
      if (find.text('取消').evaluate().isNotEmpty) {
        await tester.tap(find.text('取消'));
      }
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 30));
        if (find.text('分享 (1 个道具)').evaluate().isNotEmpty &&
            find.textContaining('预计导出包体').evaluate().isNotEmpty) {
          break;
        }
      }

      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('进入导出'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('R4-UI-01 JoystickPad 卸载生命周期回归测试', () {
    testWidgets(
        'R4-UI-01 JoystickPad 卸载后触发 onPanUpdate/onPanEnd/onPanCancel 不抛异常',
        (tester) async {
      final moveOffsets = <Offset>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: JoystickPad(onMove: moveOffsets.add),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(JoystickPad)),
      );
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump(const Duration(milliseconds: 30));
      expect(moveOffsets, isNotEmpty);

      final detector = tester.widget<GestureDetector>(
        find.descendant(
          of: find.byType(JoystickPad),
          matching: find.byType(GestureDetector),
        ),
      );

      // 在拖拽未结束时卸载 JoystickPad，随后再触发拖拽更新与复位回调
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      detector.onPanUpdate?.call(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(5, 5),
        ),
      );
      detector.onPanEnd?.call(DragEndDetails());
      detector.onPanCancel?.call();
      await gesture.cancel();
      await tester.pump(const Duration(milliseconds: 50));

      expect(tester.takeException(), isNull);
    });
  });

  group('R5-UI-01 JoystickBottomSheet 窄屏长标题防溢出测试', () {
    testWidgets('R5-UI-01 窄屏下超长 clusterName 单行省略且不触发 RenderFlex 溢出',
        (tester) async {
      const longClusterName = '这是一个非常非常长的道具簇名称用于验证窄屏下标题能够正确省略而不溢出';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 280,
                child: JoystickBottomSheet(
                  opacity: 0.9,
                  speedLevel: 3,
                  clusterName: longClusterName,
                  onMove: (_) {},
                  onConfirm: () {},
                  onCancel: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      final titleFinder = find.text('移动: $longClusterName');
      expect(titleFinder, findsOneWidget);
      final titleWidget = tester.widget<Text>(titleFinder);
      expect(titleWidget.maxLines, 1);
      expect(titleWidget.overflow, TextOverflow.ellipsis);
      final speedFinder = find.text('速度: 3档');
      expect(speedFinder, findsOneWidget);
      expect(
        tester.getTopRight(titleFinder).dx <= tester.getTopLeft(speedFinder).dx,
        isTrue,
      );
    });

    testWidgets('R5-UI-01 短标题与默认标题保持正常完整显示且无溢出', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 360,
                  child: JoystickBottomSheet(
                    opacity: 0.9,
                    speedLevel: 2,
                    clusterName: 'A点烟',
                    onMove: (_) {},
                    onConfirm: () {},
                    onCancel: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('移动: A点烟'), findsOneWidget);
      expect(find.text('速度: 2档'), findsOneWidget);
    });
  });

  group('第八轮 PAGE-01 & PAGE-02 列表并发清理、版本解析与页面状态回归', () {
    test(
        'UpdateService 与 CloudPackageService.compareVersion 严格遵循 SemVer 与非法后缀拦截',
        () {
      final update = UpdateService();
      expect(update.isNewerVersion('1.2.3', '1.2.3-rc.1'), isTrue);
      expect(update.isNewerVersion('1.2.3-rc.1', '1.2.3'), isFalse);
      expect(update.isNewerVersion('1.2.3-rc.1', '1.2.3-beta.10'), isTrue);
      expect(update.isNewerVersion('1.2.3-beta.10', '1.2.3-beta.2'), isTrue);
      expect(update.isNewerVersion('1.2.3-alpha', '1.2.3-1'), isTrue);
      expect(update.isNewerVersion('1.2a', '1.1.0'), isFalse);
      expect(update.isNewerVersion('1.2.0-', '1.1.0'), isFalse);

      expect(CloudPackageService.compareVersion('1.2.0', '1.2.0-rc.1'), 1);
      expect(CloudPackageService.compareVersion('1.2.0-rc.1', '1.2.0'), -1);
      expect(
        CloudPackageService.compareVersion('v1.2.0-rc.10+99', 'V1.2.0-rc.2+1'),
        1,
      );
      expect(CloudPackageService.compareVersion('1.2.0+build1', '1.2.0'), 0);
      expect(CloudPackageService.compareVersion('1.2a', '1.0.0'), -1);
    });

    test('CloudPackage 与 CloudPackageIndex 类型安全解析并跳过损坏单条记录', () {
      expect(
        () => CloudPackage.fromJson({'id': 'a', 'name': 'n'}),
        throwsFormatException,
      );
      expect(
        () => CloudPackage.fromJson({'id': 123, 'name': 'n', 'url': 'u'}),
        throwsFormatException,
      );
      final typedSafe = CloudPackage.fromJson({
        'id': 'pkg-safe',
        'name': 'Safe Pkg',
        'url': 'https://example.com/safe.cs2pkg',
        'version': 123,
        'description': ['bad'],
      });
      expect(typedSafe.version, '1.0.0');
      expect(typedSafe.description, '');

      final index = CloudPackageIndex.fromJson({
        'version': 'bad',
        'updated': 999,
        'sources': ['ok.json', 123, null],
        'packages': [
          'not-a-map',
          {'id': 'missing-url', 'name': 'Broken'},
          {
            'id': 'pkg-1',
            'name': 'Valid',
            'url': 'https://example.com/1.cs2pkg',
          },
        ],
      });
      expect(index.version, 1);
      expect(index.updated, isNull);
      expect(index.sources, ['ok.json']);
      expect(index.packages, hasLength(1));
      expect(index.packages.first.id, 'pkg-1');
    });

    testWidgets(
      'ShareScreen / ExportSelectScreen / GrenadeSelectDeleteScreen 初始化刷新待删队列，导出并发失效提示刷新，删页加载与删除中禁用交互与 PopScope',
      timeout: const Timeout(Duration(seconds: 40)),
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar realIsar;
        late GameMap pendingMap;
        late GameMap activeMap;
        late Grenade gActive;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r8_page01_');
          realIsar = await _openTestIsar(
            tempDir,
            'r8_page01_${DateTime.now().microsecondsSinceEpoch}',
          );
          pendingMap = GameMap(name: 'PendingDelMap', backgroundPath: '');
          activeMap = GameMap(name: 'Mirage', backgroundPath: '');
          final activeLayer =
              MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          gActive = Grenade(
            title: '存活道具1',
            type: GrenadeType.smoke,
            team: TeamType.all,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          await realIsar.writeTxn(() async {
            await realIsar.gameMaps.putAll([pendingMap, activeMap]);
            await realIsar.mapLayers.put(activeLayer);
            activeLayer.map.value = activeMap;
            await activeLayer.map.save();
            activeMap.layers.add(activeLayer);
            await activeMap.layers.save();
            await realIsar.grenades.put(gActive);
            gActive.layer.value = activeLayer;
            await gActive.layer.save();
          });
        });

        var flushCount = 0;
        var pendingCleared = false;
        Future<void> flusher() async {
          flushCount++;
          if (!pendingCleared && realIsar.isOpen) {
            pendingCleared = true;
            await realIsar.writeTxn(() async {
              await realIsar.gameMaps.delete(pendingMap.id);
            });
          }
        }

        MapManagementService.registerPendingDeleteFlusher(realIsar, flusher);
        var gateDelete = false;
        Completer<void>? deleteEntered;
        Completer<void>? deleteGate;
        final proxyIsar = _PageGateWriteTxnIsar(
          realIsar,
          onWriteTxn: () async {
            if (!gateDelete) return;
            final entered = deleteEntered;
            if (entered != null && !entered.isCompleted) {
              entered.complete();
            }
            final gate = deleteGate;
            if (gate != null && !gate.isCompleted) {
              await gate.future;
            }
          },
        );

        addTearDown(() async {
          final gate = deleteGate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
          }
          MapManagementService.unregisterPendingDeleteFlusher(
            realIsar,
            flusher,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
        });

        // 1) ShareScreen 初始化刷新待删队列
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: const MaterialApp(home: ShareScreen()),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('数据库中共有 1 个道具').evaluate().isNotEmpty) break;
        }
        expect(flushCount, 1);
        expect(find.text('数据库中共有 1 个道具'), findsOneWidget);

        // 2) ExportSelectScreen 初始化刷新待删队列 + 导出前二次查库发现已删时中止提示并刷新
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(realIsar)],
            child: const MaterialApp(home: ExportSelectScreen(mode: 0)),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('分享 (1 个道具)').evaluate().isNotEmpty &&
              find.textContaining('预计导出包体').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(flushCount, 2);

        await tester.runAsync(() async {
          await realIsar
              .writeTxn(() async => realIsar.grenades.delete(gActive.id));
        });
        await tester.tap(find.text('分享 (1 个道具)'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.text('所选道具已不存在，已刷新列表').evaluate().isNotEmpty) break;
        }
        expect(find.text('所选道具已不存在，已刷新列表'), findsOneWidget);
        expect(find.text('分享 (0 个道具)'), findsOneWidget);
        expect(flushCount, 3);

        // 3) GrenadeSelectDeleteScreen 刷新待删 + 确认框返回时若已不存在则中止提示
        late Grenade gDeleteMissing;
        late Grenade gDeleteLocked;
        await tester.runAsync(() async {
          final layer = (await realIsar.mapLayers.where().findAll()).first;
          gDeleteMissing = Grenade(
            title: '将被并发删',
            type: GrenadeType.flash,
            xRatio: 0.2,
            yRatio: 0.2,
          );
          gDeleteLocked = Grenade(
            title: '锁定删道具',
            type: GrenadeType.he,
            xRatio: 0.3,
            yRatio: 0.3,
          );
          await realIsar.writeTxn(() async {
            await realIsar.grenades.putAll([gDeleteMissing, gDeleteLocked]);
            gDeleteMissing.layer.value = layer;
            gDeleteLocked.layer.value = layer;
            await gDeleteMissing.layer.save();
            await gDeleteLocked.layer.save();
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
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const GrenadeSelectDeleteScreen(),
                        ),
                      );
                    },
                    child: const Text('进入批量删除'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('进入批量删除'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (flushCount >= 4 && dropdownFinder.evaluate().isNotEmpty) {
            final btn = tester.widget<DropdownButton<GameMap>>(dropdownFinder);
            if (btn.items != null && btn.items!.isNotEmpty) break;
          }
        }
        expect(flushCount, 4);
        await tester.pump();

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('将被并发删').evaluate().isNotEmpty) break;
        }
        expect(find.text('将被并发删'), findsOneWidget);

        await tester.tap(find.text('将被并发删'));
        await tester.pump();
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        await tester.runAsync(() async {
          await realIsar.writeTxn(
              () async => realIsar.grenades.delete(gDeleteMissing.id));
        });
        await tester.tap(find.text('删除'));
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.text('所选道具已不存在，已刷新列表').evaluate().isNotEmpty &&
              find.text('将被并发删').evaluate().isEmpty &&
              find.text('锁定删道具').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.text('所选道具已不存在，已刷新列表'), findsOneWidget);
        expect(find.text('将被并发删'), findsNothing);

        // 4) 删除进行中禁用全选/切图/删除/预览并通过 PopScope(canPop: false) 阻止返回
        ScaffoldMessenger.of(
          tester.element(find.byType(GrenadeSelectDeleteScreen)),
        ).removeCurrentSnackBar();
        await tester.pumpAndSettle();
        await tester.tap(find.text('锁定删道具'));
        await tester.pump();
        gateDelete = true;
        final enteredGate = Completer<void>();
        final releaseGate = Completer<void>();
        deleteEntered = enteredGate;
        deleteGate = releaseGate;
        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pump();
        for (var i = 0; i < 60 && !enteredGate.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(enteredGate.isCompleted, isTrue);

        final selectAllBtn = tester.widget<TextButton>(
          find.ancestor(
            of: find.text('取消全选'),
            matching: find.bySubtype<TextButton>(),
          ),
        );
        expect(selectAllBtn.onPressed, isNull);
        final mapDropdown = tester.widget<DropdownButtonFormField<GameMap>>(
          find.byType(DropdownButtonFormField<GameMap>),
        );
        expect(mapDropdown.onChanged, isNull);
        final popScope = tester.widget<PopScope<dynamic>>(
          find
              .descendant(
                of: find.byType(GrenadeSelectDeleteScreen),
                matching: find.bySubtype<PopScope<dynamic>>(),
              )
              .first,
        );
        expect(popScope.canPop, isFalse);

        releaseGate.complete();
        gateDelete = false;
        for (var i = 0; i < 120; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          if (find.text('已删除 1 个道具').evaluate().isNotEmpty ||
              find.textContaining('删除失败').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.textContaining('删除失败'), findsNothing);
        expect(realIsar.grenades.countSync(), 0);
        expect(find.text('已删除 1 个道具'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'CloudPackagesScreen 下载中禁用切源与刷新；ImportScreen 忙碌中禁用在线库与历史详情；VersionedFileImage 解码失败驱逐缓存',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        late File brokenImg;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r8_page02_');
          isar = await _openTestIsar(
            tempDir,
            'r8_page02_${DateTime.now().microsecondsSinceEpoch}',
          );
          brokenImg = File(p.join(tempDir.path, 'broken.png'));
          await brokenImg.writeAsBytes([1, 2, 3, 4], flush: true);
          await isar.writeTxn(() async {
            await isar.importHistorys.put(
              ImportHistory(
                fileName: 'history.cs2pkg',
                importedAt: DateTime(2026, 1, 1),
                newCount: 1,
                updatedCount: 0,
              ),
            );
          });
        });

        FilePicker? prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {}
        final delayedPicker = _DelayedUiFilePicker();
        FilePicker.platform = delayedPicker;
        final downloadGate = Completer<void>();
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);

        addTearDown(() async {
          if (!downloadGate.isCompleted) downloadGate.complete();
          delayedPicker.complete(null);
          FilePicker.platform = prevPicker ?? FilePickerWindows();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        // 1) CloudPackagesScreen 下载中禁用切源与刷新按钮
        await HttpOverrides.runZoned(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: CloudPackagesScreen()),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('CloudPkg1').evaluate().isNotEmpty) break;
          }
          expect(find.text('CloudPkg1'), findsOneWidget);

          await tester.tap(find.byIcon(Icons.download).first);
          await tester.pump();

          final sourceBtn = tester.widget<PopupMenuButton<bool>>(
            find.byType(PopupMenuButton<bool>),
          );
          final refreshBtn = tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.refresh),
          );
          expect(sourceBtn.enabled, isFalse);
          expect(refreshBtn.onPressed, isNull);

          await tester.tap(find.byIcon(Icons.close));
          await tester.pump();
          downloadGate.complete();
        }, createHttpClient: (_) => _MockCloudPackagesHttpClient(downloadGate));

        // 2) ImportScreen _isPickingFile 时禁用“浏览在线道具库”与历史详情点击
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(home: ImportScreen()),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }

        delayedPicker.startPending();
        await tester.tap(find.text('选择文件'));
        await tester.pump();

        final cloudBtn = tester.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('浏览在线道具库'),
            matching: find.bySubtype<OutlinedButton>(),
          ),
        );
        expect(cloudBtn.onPressed, isNull);

        await tester.tap(find.text('导入历史'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('history.cs2pkg'));
        await tester.pump();
        expect(find.byType(ImportHistoryDetailScreen), findsNothing);

        delayedPicker.complete(null);
        await tester.pump();

        // 3) VersionedFileImage._loadAsync 解码失败驱逐 imageCache 并 rethrow
        final provider =
            imageProviderFromPath(brokenImg.path)! as VersionedFileImage;
        final cache = PaintingBinding.instance.imageCache;
        cache.clear();
        var caughtError = false;
        final completer = Completer<void>();
        final stream = provider.resolve(ImageConfiguration.empty);
        late final ImageStreamListener listener;
        listener = ImageStreamListener(
          (_, __) {
            stream.removeListener(listener);
            if (!completer.isCompleted) completer.complete();
          },
          onError: (Object error, StackTrace? stackTrace) {
            caughtError = true;
            stream.removeListener(listener);
            if (!completer.isCompleted) completer.complete();
          },
        );
        stream.addListener(listener);
        for (var i = 0; i < 50 && !completer.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(completer.isCompleted, isTrue);
        expect(caughtError, isTrue);
        expect(cache.statusForKey(provider).tracked, isFalse);
      },
    );
  });

  group('第十轮 UpdateInfo 与更新解析回归', () {
    test('UpdateInfo.fromJson 对 versionCode 执行严格类型与有限性守卫', () {
      expect(
          UpdateInfo.fromJson({'versionCode': double.infinity}).versionCode, 0);
      expect(
        UpdateInfo.fromJson({'versionCode': double.negativeInfinity})
            .versionCode,
        0,
      );
      expect(UpdateInfo.fromJson({'versionCode': double.nan}).versionCode, 0);
      expect(UpdateInfo.fromJson({'versionCode': ' 42 '}).versionCode, 42);
      expect(UpdateInfo.fromJson({'versionCode': '-7'}).versionCode, -7);
      expect(UpdateInfo.fromJson({'versionCode': 'bad'}).versionCode, 0);
      expect(UpdateInfo.fromJson({'versionCode': ''}).versionCode, 0);
      expect(UpdateInfo.fromJson({'versionCode': 12.9}).versionCode, 12);
      expect(UpdateInfo.fromJson({'versionCode': 100}).versionCode, 100);
      expect(UpdateInfo.fromJson({'versionCode': null}).versionCode, 0);
      expect(UpdateInfo.fromJson({'versionCode': true}).versionCode, 0);
      expect(
        UpdateInfo.fromJson({
          'versionCode': const {'v': 1}
        }).versionCode,
        0,
      );
      expect(
        UpdateInfo.fromJson({
          'versionCode': const [1]
        }).versionCode,
        0,
      );

      final parsed = UpdateInfo.fromJson({
        'versionCode': ' 18 ',
        'versionName': 123,
        'content': 'fix',
        'downloadUrl': 'https://example.com/app.zip',
        'forceUpdate': true,
      });
      expect(parsed.versionCode, 18);
      expect(parsed.versionName, '123');
      expect(parsed.content, 'fix');
      expect(parsed.downloadUrl, 'https://example.com/app.zip');
      expect(parsed.forceUpdate, isTrue);
    });
  });

  group('第十二轮 S2-UI 窄视口适配、路由防重入与历史详情安全加载回归', () {
    testWidgets(
      'CloudPackagesScreen / ShareScreen / SelectAllBar / ImportPreviewScreen 在极窄或矮视口无溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r12_s2_layout_');
          isar = await _openTestIsar(
            tempDir,
            'r12_s2_layout_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g = Grenade(
            title: 'A1烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(g);
            g.layer.value = layer;
            g.layer.saveSync();
            layer.grenades.add(g);
            layer.grenades.saveSync();
          });
        });

        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        // 1) CloudPackagesScreen 极窄视口 + 超长标签不溢出
        tester.view.physicalSize = const Size(280, 600);
        tester.view.devicePixelRatio = 1.0;
        final downloadGate = Completer<void>();
        addTearDown(() {
          if (!downloadGate.isCompleted) downloadGate.complete();
        });
        await HttpOverrides.runZoned(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: CloudPackagesScreen()),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('LongTagPkg').evaluate().isNotEmpty) break;
          }
          expect(find.text('LongTagPkg'), findsOneWidget);
          expect(find.byType(Wrap), findsWidgets);
          expect(tester.takeException(), isNull);
        }, createHttpClient: (_) => _MockLongTagCloudHttpClient(downloadGate));

        // 2) ShareScreen 矮视口可滚动无溢出且含 LayoutBuilder/ConstrainedBox
        tester.view.physicalSize = const Size(360, 320);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: const ShareScreen(),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('选择要分享的道具').evaluate().isNotEmpty) break;
        }
        expect(find.text('选择要分享的道具'), findsOneWidget);
        expect(find.byType(SingleChildScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('选择地图'));
        await tester.pumpAndSettle();
        expect(find.text('选择要分享的地图'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 3) ImportPreviewSelectAllBar 与 ExportSelectAllBar 极窄视口不溢出
        tester.view.physicalSize = const Size(180, 220);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  ImportPreviewSelectAllBar(
                    selectedInCurrent: 123,
                    currentTotal: 456,
                    totalSelectedCount: 789,
                    onToggleSelectAll: () {},
                  ),
                  ExportSelectAllBar(
                    value: true,
                    tristate: false,
                    label: '全选所有地图 (1234/5678)',
                    onToggle: () {},
                    trailing: const Text(
                      '共选 9999 个超长汇总文本',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        // 4) ImportPreviewScreen 错误态矮视口外包 SingleChildScrollView 不溢出
        tester.view.physicalSize = const Size(320, 200);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: ImportPreviewScreen(
                filePath: p.join(tempDir.path, 'missing_pkg.cs2pkg'),
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('返回').evaluate().isNotEmpty) break;
        }
        expect(find.text('返回'), findsOneWidget);
        expect(find.byType(SingleChildScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ShareScreen / ImportScreen 连续快速点击仅压入单层路由且非忙碌保留回调非空',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1.0;
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r12_s2_share_imp_');
          isar = await _openTestIsar(
            tempDir,
            'r12_s2_share_imp_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g1 = Grenade(
            title: '导入测试烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
            uniqueId: 'r12-share-imp-g1',
          );
          final history = ImportHistory(
            fileName: 'reentry.cs2pkg',
            importedAt: DateTime(2026, 2, 1),
            newCount: 1,
            updatedCount: 0,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(g1);
            g1.layer.value = layer;
            g1.layer.saveSync();
            layer.grenades.add(g1);
            layer.grenades.saveSync();
            isar.importHistorys.putSync(history);
            history.grenades.add(g1);
            history.grenades.saveSync();
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);

        addTearDown(() async {
          tester.view.reset();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        // 1) ShareScreen 连点只压入 1 层 ExportSelectScreen
        final shareObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              key: const ValueKey('r12_share_app'),
              navigatorObservers: [shareObserver],
              home: const ShareScreen(),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('选择要分享的道具').evaluate().isNotEmpty) break;
        }
        await tester.tap(find.text('选择要分享的道具'));
        await tester.tap(find.text('选择要分享的道具'), warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(shareObserver.pushedCount, 1);
        expect(find.byType(ExportSelectScreen), findsOneWidget);
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('选择地图').evaluate().isNotEmpty) break;
        }
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        expect(find.byType(ExportSelectScreen), findsNothing);
        await tester.tap(find.text('选择要分享的道具'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(shareObserver.pushedCount, 2);
        expect(find.byType(ExportSelectScreen), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();

        // 2) ImportScreen 非忙碌时保持回调非空且连点只压入单层路由
        final importObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              key: const ValueKey('r12_import_app'),
              navigatorObservers: [importObserver],
              home: const ImportScreen(),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        final cloudBtn = tester.widget<OutlinedButton>(
          find.ancestor(
            of: find.text('浏览在线道具库'),
            matching: find.bySubtype<OutlinedButton>(),
          ),
        );
        expect(cloudBtn.onPressed, isNotNull);

        final cloudNavGate = Completer<void>();
        addTearDown(() {
          if (!cloudNavGate.isCompleted) cloudNavGate.complete();
        });
        await HttpOverrides.runZoned(() async {
          await tester.tap(find.text('浏览在线道具库'));
          await tester.tap(find.text('浏览在线道具库'), warnIfMissed: false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(importObserver.pushedCount, 1);
          expect(find.byType(CloudPackagesScreen), findsOneWidget);
        }, createHttpClient: (_) => _MockCloudPackagesHttpClient(cloudNavGate));

        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();
        expect(find.byType(CloudPackagesScreen), findsNothing);

        await tester.tap(find.text('导入历史'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        final historyTile = tester.widget<ListTile>(
          find.ancestor(
            of: find.text('reentry.cs2pkg'),
            matching: find.byType(ListTile),
          ),
        );
        expect(historyTile.onTap, isNotNull);
        final beforeHistoryPush = importObserver.pushedCount;
        await tester.tap(find.text('reentry.cs2pkg'));
        await tester.tap(find.text('reentry.cs2pkg'), warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(importObserver.pushedCount - beforeHistoryPush, 1);
        expect(find.byType(ImportHistoryDetailScreen), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
      },
    );

    testWidgets(
      'ImportPreviewScreen 道具与墓碑预览连续快速点击仅压入单层路由',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1.0;
        late Directory tempDir;
        late Isar isar;
        late String previewPkgPath;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r12_s2_preview_');
          isar = await _openTestIsar(
            tempDir,
            'r12_s2_preview_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g1 = Grenade(
            title: '导入测试烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
            uniqueId: 'r12-local-tombstone-target',
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(g1);
            g1.layer.value = layer;
            g1.layer.saveSync();
            layer.grenades.add(g1);
            layer.grenades.saveSync();
          });

          previewPkgPath = p.join(tempDir.path, 'reentry_preview.cs2pkg');
          final stageDir = Directory(p.join(tempDir.path, 'stage'))
            ..createSync();
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: stageDir.path,
              zipPath: previewPkgPath,
              jsonData: jsonEncode({
                'schemaVersion': lanSyncSchemaVersion,
                'packageType': packageTypeLanSync,
                'maps': [
                  {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                ],
                'grenades': [
                  {
                    'uniqueId': 'r12-pkg-grenade',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': '包内新闪',
                    'type': GrenadeType.flash,
                    'team': TeamType.t,
                    'x': 0.5,
                    'y': 0.5,
                    'createdAt': nowMs,
                    'updatedAt': nowMs,
                    'steps': const <Map<String, dynamic>>[],
                  },
                ],
                'grenadeTombstones': [
                  {
                    'uniqueId': 'r12-local-tombstone-target',
                    'mapName': 'Mirage',
                    'deletedAt': nowMs,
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
          tester.view.reset();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final previewObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              key: const ValueKey('r12_preview_app'),
              navigatorObservers: [previewObserver],
              home: ImportPreviewScreen(
                filePath: previewPkgPath,
                importMode: ImportPackageMode.lanSync,
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.text('包内新闪').evaluate().isNotEmpty) break;
        }
        expect(find.text('包内新闪'), findsOneWidget);
        expect(find.text('导入测试烟'), findsOneWidget);

        final grenadePreviewBtn = find.byIcon(Icons.visibility).first;
        await tester.tap(grenadePreviewBtn);
        await tester.tap(grenadePreviewBtn, warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(previewObserver.pushedCount, 1);
        expect(find.byType(GrenadePreviewScreen), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));

        final tombstonePreviewBtn = find.byIcon(Icons.visibility).last;
        await tester.tap(tombstonePreviewBtn);
        await tester.tap(tombstonePreviewBtn, warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(previewObserver.pushedCount, 2);
        expect(find.byType(GrenadePreviewScreen), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'ExportSelectScreen _previewGrenade 连续快速点击仅压入单层路由',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1.0;
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r12_s2_export_');
          isar = await _openTestIsar(
            tempDir,
            'r12_s2_export_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g1 = Grenade(
            title: '导出防重入烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(g1);
            g1.layer.value = layer;
            g1.layer.saveSync();
            layer.grenades.add(g1);
            layer.grenades.saveSync();
          });
        });

        try {
          final exportObserver = _CountingNavigatorObserver();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                key: const ValueKey('r12_export_app'),
                navigatorObservers: [exportObserver],
                home: const ExportSelectScreen(mode: 0),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('Mirage').evaluate().isNotEmpty &&
                find.textContaining('预计导出包体').evaluate().isNotEmpty) {
              break;
            }
          }
          await tester.tap(find.text('Mirage'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final exportPreviewBtn = find.byIcon(Icons.visibility).first;
          await tester.tap(exportPreviewBtn);
          await tester.tap(exportPreviewBtn, warnIfMissed: false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(exportObserver.pushedCount, 1);
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);
        } finally {
          tester.view.reset();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        }
      },
    );

    testWidgets(
      'ImportHistoryDetailScreen 关联/回读防重入与异步销毁后安全加载无异常',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1.0;
        late Directory tempDir;
        late Isar isar;
        late ImportHistory linkedHistory;
        late ImportHistory fallbackHistory;
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r12_s2_history_');
          isar = await _openTestIsar(
            tempDir,
            'r12_s2_history_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final linkedGrenade = Grenade(
            title: '关联道具烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
            uniqueId: 'r12-hist-linked',
          );
          final fallbackGrenade = Grenade(
            title: '回读道具闪',
            type: GrenadeType.flash,
            team: TeamType.ct,
            xRatio: 0.6,
            yRatio: 0.6,
            uniqueId: 'r12-hist-fallback',
          );
          linkedHistory = ImportHistory(
            fileName: 'linked.cs2pkg',
            importedAt: DateTime(2026, 2, 1),
            newCount: 1,
            updatedCount: 0,
          );
          fallbackHistory = ImportHistory(
            fileName: 'fallback_pkg.cs2pkg',
            importedAt: DateTime(2026, 2, 2),
            newCount: 1,
            updatedCount: 0,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putAllSync([linkedGrenade, fallbackGrenade]);
            linkedGrenade.layer.value = layer;
            fallbackGrenade.layer.value = layer;
            linkedGrenade.layer.saveSync();
            fallbackGrenade.layer.saveSync();
            isar.importHistorys.putAllSync([linkedHistory, fallbackHistory]);
            linkedHistory.grenades.add(linkedGrenade);
            linkedHistory.grenades.saveSync();
          });

          final pkgPath = p.join(tempDir.path, 'fallback_pkg.cs2pkg');
          final stageDir = Directory(p.join(tempDir.path, 'stage'))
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
                    'uniqueId': 'r12-hist-fallback',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': '回读道具闪',
                    'type': GrenadeType.flash,
                    'team': TeamType.ct,
                    'x': 0.6,
                    'y': 0.6,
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

        Completer<void>? pathEntered;
        Completer<void>? pathGate;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (call) async {
          final entered = pathEntered;
          if (entered != null && !entered.isCompleted) {
            entered.complete();
          }
          final gate = pathGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
          return tempDir.path;
        });

        try {
          // 1) 关联道具列表连点仅压入单层 GrenadeDetailScreen
          final linkedObserver = _CountingNavigatorObserver();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                key: const ValueKey('r12_hist_linked_app'),
                navigatorObservers: [linkedObserver],
                home: ImportHistoryDetailScreen(historyId: linkedHistory.id),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text('关联道具烟').evaluate().isNotEmpty) break;
          }
          expect(find.text('关联道具烟'), findsOneWidget);
          await tester.tap(find.text('关联道具烟'));
          await tester.tap(find.text('关联道具烟'), warnIfMissed: false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(linkedObserver.pushedCount, 1);
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          // 2) 回读原始包列表连点仅压入单层 GrenadeDetailScreen
          final fallbackObserver = _CountingNavigatorObserver();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                key: const ValueKey('r12_hist_fallback_app'),
                navigatorObservers: [fallbackObserver],
                home: ImportHistoryDetailScreen(historyId: fallbackHistory.id),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text('回读道具闪').evaluate().isNotEmpty) break;
          }
          expect(find.text('回读道具闪'), findsOneWidget);
          await tester.tap(find.text('回读道具闪'));
          await tester.tap(find.text('回读道具闪'), warnIfMissed: false);
          await tester.pump();
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 25));
            if (find.byType(GrenadeDetailScreen).evaluate().isNotEmpty &&
                find.byType(CircularProgressIndicator).evaluate().isEmpty) {
              break;
            }
          }
          expect(fallbackObserver.pushedCount, 1);
          expect(find.byType(GrenadeDetailScreen), findsOneWidget);

          // 3) 异步加载未完成时销毁页面再完成异步回调不抛异常
          pathEntered = Completer<void>();
          pathGate = Completer<void>();
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                key: const ValueKey('r12_hist_dispose_app'),
                home: ImportHistoryDetailScreen(historyId: fallbackHistory.id),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 30 && !pathEntered.isCompleted; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(pathEntered.isCompleted, isTrue);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          pathGate.complete();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 300)),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        } finally {
          final gate = pathGate;
          if (gate != null && !gate.isCompleted) {
            gate.complete();
          }
          tester.view.reset();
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
        }
      },
    );
  });

  group('R13-S2-01 导入冲突弹窗矮视口防溢出回归', () {
    testWidgets('矮视口多冲突条目下 showImportConflictNoticeDialog 可滚动且不溢出',
        (tester) async {
      tester.view.physicalSize = const Size(400, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );

      final items = List.generate(
        7,
        (i) => GrenadePreviewItem(
          rawData: const {},
          uniqueId: 'r13-notice-$i',
          title: '较新冲突道具_$i',
          type: GrenadeType.smoke,
          mapName: 'Mirage',
          layerName: 'Default',
          status: ImportStatus.skip,
          updatedAt: DateTime(2026, 1, 1),
        ),
      );
      final notice = ImportConflictNotice(
        newerLocalGrenades: items,
        newerLocalDeleteConflicts: items,
        newerLocalFavoriteFolderDeletes: List.generate(7, (i) => '收藏夹_$i'),
      );

      final confirmFuture = showImportConflictNoticeDialog(hostContext, notice);
      await tester.pumpAndSettle();
      expect(find.text('发现同步冲突'), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('还有 3 条冲突未展开'));
      expect(find.text('还有 3 条冲突未展开'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('继续导入'));
      await _waitDialogDismissed(tester);
      expect(await confirmFuture, isTrue);
      expect(tester.takeException(), isNull);

      final cancelFuture = showImportConflictNoticeDialog(hostContext, notice);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await _waitDialogDismissed(tester);
      expect(await cancelFuture, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('矮视口多冲突信息下标签与区域冲突弹窗可滚动且不溢出', (tester) async {
      tester.view.physicalSize = const Size(400, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late BuildContext hostContext;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );

      final tagFuture = showImportTagConflictDialog(
        hostContext,
        TagConflictItem(
          type: TagConflictType.semanticMatch,
          sharedTag: PackageTagData(
            tagUuid: 'r13-tag-uuid',
            mapName: 'Mirage_${List.filled(12, 'LongMap').join('_')}',
            name: '分享侧超长标签_${List.filled(12, 'Tag').join('_')}',
            dimension: TagDimension.area,
            colorValue: 0xFF2196F3,
            isSystem: false,
            updatedAt: 1700000000000,
          ),
          localTag: Tag(
            tagUuid: 'r13-local-tag-uuid',
            name: '本地侧超长标签_${List.filled(12, 'Local').join('_')}',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.area,
            mapId: 1,
          ),
        ),
        index: 1,
        total: 3,
      );
      await tester.pumpAndSettle();
      expect(find.text('标签冲突 1/3'), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.ensureVisible(find.text('接下来的冲突也一样操作'));
      await tester.tap(find.text('接下来的冲突也一样操作'));
      await tester.pump();
      await tester.tap(find.text('用分享'));
      await _waitDialogDismissed(tester);
      final tagResult = await tagFuture;
      expect(tagResult?.resolution, ImportTagConflictResolution.shared);
      expect(tagResult?.applyToRemaining, isTrue);
      expect(tester.takeException(), isNull);

      final areaFuture = showImportAreaConflictDialog(
        hostContext,
        AreaConflictGroup(
          tagUuid: 'r13-area-uuid',
          tagName: 'A区长名称_${List.filled(10, 'Area').join('_')}',
          mapName: 'Mirage',
          layers: List.generate(24, (i) => 'Layer_$i'),
        ),
        index: 2,
        total: 4,
      );
      await tester.pumpAndSettle();
      expect(find.text('区域冲突 2/4'), findsOneWidget);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('本地保留'));
      await _waitDialogDismissed(tester);
      final areaResult = await areaFuture;
      expect(areaResult?.resolution, ImportAreaConflictResolution.keepLocal);
      expect(areaResult?.applyToRemaining, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('R14-S2 回归测试', () {
    testWidgets(
      'DataTransferHubScreen 卡片连点防重入且返回后复位可继续导航',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r14_s2_hub_');
          isar = await _openTestIsar(
            tempDir,
            'r14_s2_hub_${DateTime.now().microsecondsSinceEpoch}',
          );
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);

        addTearDown(() async {
          tester.view.reset();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final observer = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [observer],
              home: const DataTransferHubScreen(),
            ),
          ),
        );
        await tester.pump();

        Future<void> popAndWait() async {
          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump(const Duration(milliseconds: 250));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump();
        }

        // 连点“导入道具包”仅压入 1 层 ImportScreen
        await tester.tap(find.text('导入道具包'));
        await tester.tap(find.text('导入道具包'), warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(observer.pushedCount, 1);
        expect(find.byType(ImportScreen), findsOneWidget);
        await popAndWait();
        expect(find.byType(ImportScreen), findsNothing);

        // 返回后 _isNavigating 复位，连点“导出与分享”仅压入 1 层 ShareScreen
        await tester.tap(find.text('导出与分享'));
        await tester.tap(find.text('导出与分享'), warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(observer.pushedCount, 2);
        expect(find.byType(ShareScreen), findsOneWidget);
        await popAndWait();
        expect(find.byType(ShareScreen), findsNothing);

        // 返回后连点“局域网同步”仅压入 1 层 LanSyncScreen
        await tester.tap(find.text('局域网同步'));
        await tester.tap(find.text('局域网同步'), warnIfMissed: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(observer.pushedCount, 3);
        expect(find.byType(LanSyncScreen), findsOneWidget);
        await popAndWait();
        expect(find.byType(LanSyncScreen), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets('ImportPreviewSelectAllBar 部分选中呈现三态半选并支持切换回调', (tester) async {
      var toggleCount = 0;

      Future<void> pumpBar(int selected, int total) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ImportPreviewSelectAllBar(
                selectedInCurrent: selected,
                currentTotal: total,
                totalSelectedCount: selected,
                onToggleSelectAll: () => toggleCount++,
              ),
            ),
          ),
        );
      }

      await pumpBar(0, 4);
      var checkbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(checkbox.value, isFalse);
      expect(checkbox.tristate, isFalse);

      await pumpBar(2, 4);
      checkbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(checkbox.value, isNull);
      expect(checkbox.tristate, isTrue);

      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      expect(toggleCount, 1);

      await pumpBar(4, 4);
      checkbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(checkbox.value, isTrue);
      expect(checkbox.tristate, isFalse);

      await pumpBar(0, 0);
      checkbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(checkbox.value, isFalse);
      expect(checkbox.tristate, isFalse);
    });

    testWidgets(
      'CloudPackagesScreen 错误态常规居中且矮视口可滚动不溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r14_s2_cloud_');
          isar = await _openTestIsar(
            tempDir,
            'r14_s2_cloud_${DateTime.now().microsecondsSinceEpoch}',
          );
        });

        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final errorHttp = _ErrorCloudHttpClient();
        await HttpOverrides.runZoned(() async {
          tester.view.physicalSize = const Size(400, 600);
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(home: CloudPackagesScreen()),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text('无法连接到云端仓库').evaluate().isNotEmpty) break;
          }
          expect(find.text('无法连接到云端仓库'), findsOneWidget);
          expect(find.text('重试'), findsOneWidget);
          expect(
            find.ancestor(
              of: find.byType(SingleChildScrollView),
              matching: find.byType(Center),
            ),
            findsOneWidget,
          );
          final normalCenterY = tester.getCenter(find.text('无法连接到云端仓库')).dy;
          expect(normalCenterY, inInclusiveRange(220, 420));
          expect(tester.takeException(), isNull);

          tester.view.physicalSize = const Size(320, 140);
          tester.view.devicePixelRatio = 1.0;
          await tester.pump();
          expect(tester.takeException(), isNull);

          await tester.ensureVisible(find.text('重试'));
          await tester.tap(find.text('重试'));
          await tester.pump();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (errorHttp.requestCount >= 2 &&
                find.text('重试').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(errorHttp.requestCount, greaterThanOrEqualTo(2));
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, createHttpClient: (_) => errorHttp);
      },
    );

    testWidgets(
      'ImportScreen 历史空态常规居中且矮视口可滚动不溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r14_s2_hist_');
          isar = await _openTestIsar(
            tempDir,
            'r14_s2_hist_${DateTime.now().microsecondsSinceEpoch}',
          );
        });

        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: const MaterialApp(home: ImportScreen()),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.tap(find.text('导入历史'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('暂无导入记录'), findsOneWidget);
        final historyScrollFinder = find.ancestor(
          of: find.text('暂无导入记录'),
          matching: find.byType(SingleChildScrollView),
        );
        expect(historyScrollFinder, findsOneWidget);
        expect(
          find.ancestor(
            of: historyScrollFinder,
            matching: find.byType(Center),
          ),
          findsOneWidget,
        );
        final historyCenterY = tester.getCenter(find.text('暂无导入记录')).dy;
        expect(historyCenterY, inInclusiveRange(220, 460));
        expect(tester.takeException(), isNull);

        tester.view.physicalSize = const Size(320, 140);
        tester.view.devicePixelRatio = 1.0;
        await tester.pump();
        expect(tester.takeException(), isNull);

        await tester.drag(historyScrollFinder, const Offset(0, -60));
        await tester.pump();
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
      },
    );
  });

  group('第十六轮 R15-S7 设置页弹窗滚动、窄屏响应式与防重入回归', () {
    testWidgets(
      'R15-S7-01: HotkeyEditorDialog 与恢复默认快捷键确认框在矮视口下可滚动不溢出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        SettingsService.debugIsDesktopOverride = true;
        late Directory tempDir;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r15_s7_01_hotkey_');
        });
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          SettingsService.debugIsDesktopOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final size in const [Size(360, 320), Size(640, 360)]) {
          tester.view.physicalSize = size;
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showDialog<void>(
                      context: ctx,
                      builder: (_) => HotkeyEditorDialog(
                        action: HotkeyAction.toggleOverlay,
                        label: '显示/隐藏悬浮窗',
                        currentConfig: HotkeyConfig(
                          key: LogicalKeyboardKey.keyG,
                          modifiers: const {},
                        ),
                        onSave: (_) async => null,
                      ),
                    ),
                    child: const Text('打开热键编辑'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开热键编辑'));
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
          expect(dialog.scrollable, isTrue);

          await tester.ensureVisible(find.text('取消'));
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
        }

        tester.view.physicalSize = const Size(360, 320);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('快捷键与悬浮窗'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('恢复默认快捷键'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('恢复默认快捷键'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final resetDialog =
            tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(resetDialog.scrollable, isTrue);
        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
      },
    );

    testWidgets(
      'R15-S7-02: SettingsScreen 在 320px 窄屏展开不溢出且常规宽屏保持单行布局',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        SettingsService.debugIsDesktopOverride = true;
        late Directory tempDir;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r15_s7_02_narrow_');
        });
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          SettingsService.debugIsDesktopOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // 1) 常规桌面宽屏：主题模式保持 ListTile.trailing，连接线颜色保持单行
        tester.view.physicalSize = const Size(1280, 900);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final themeTileFinder = find.ancestor(
          of: find.text('主题模式'),
          matching: find.byType(ListTile),
        );
        final themeTile = tester.widget<ListTile>(themeTileFinder);
        expect(themeTile.trailing, isA<SegmentedButton<int>>());

        final colorWrapFinder = find.descendant(
          of: find.byType(MapDisplaySection),
          matching: find.byType(Wrap),
        );
        expect(colorWrapFinder, findsOneWidget);
        final wideCircles = find.descendant(
          of: colorWrapFinder,
          matching: find.byType(GestureDetector),
        );
        final firstWideY = tester.getTopLeft(wideCircles.first).dy;
        final lastWideY = tester.getTopLeft(wideCircles.last).dy;
        expect(lastWideY, closeTo(firstWideY, 0.1));

        // 2) 320px 窄屏桌面模式：展开全部设置分类均不溢出，且主题模式换行、颜色圆点安全折行
        tester.view.physicalSize = const Size(320, 640);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final narrowTitlePos = tester.getBottomLeft(find.text('主题模式'));
        final narrowSegPos = tester.getTopLeft(
          find.descendant(
            of: find.byType(GeneralAppearanceSection),
            matching: find.byType(SegmentedButton<int>),
          ),
        );
        expect(narrowSegPos.dy, greaterThan(narrowTitlePos.dy));

        final narrowCircles = find.descendant(
          of: colorWrapFinder,
          matching: find.byType(GestureDetector),
        );
        expect(
          tester.getTopLeft(narrowCircles.last).dy,
          greaterThan(tester.getTopLeft(narrowCircles.first).dy),
        );

        await tester.scrollUntilVisible(
          find.text('快捷键与悬浮窗'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.scrollUntilVisible(
          find.text('恢复默认快捷键'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.scrollUntilVisible(
          find.text('数据管理'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('清理孤儿媒体文件'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 3) 320px 移动端模式：切至摇杆移动并展开滑块行均不溢出
        SettingsService.debugIsDesktopOverride = false;
        final mobileSettings = SettingsService();
        await tester.runAsync(() async {
          await mobileSettings.init();
          await mobileSettings.setMarkerMoveMode(1);
        });
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: SettingsScreen(
                key: const ValueKey('mobile_narrow'),
                settingsService: mobileSettings,
                isActiveTab: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('移动速度'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R15-S7-03: 连点清理孤儿媒体、重导入默认区域、批量选择删除及并发静态调用均只触发单次操作',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r15_s7_03_reentry_');
          isar = await _openTestIsar(tempDir, 'r15_s7_03_reentry');
          await isar.writeTxn(() async {
            await isar.grenadeSteps.put(
              GrenadeStep(title: 'R15孤儿步骤', description: '', stepIndex: 0),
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
            if (await tempDir.exists()) await tempDir.delete(recursive: true);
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
        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();

        Future<void> waitDialogAppeared(String titleText) async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text(titleText).evaluate().isNotEmpty) break;
          }
          await tester.pumpAndSettle();
        }

        // 1) 连点“清理孤儿媒体文件”只弹出单个确认框，取消后可再次打开
        await tester.ensureVisible(find.text('清理孤儿媒体文件'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('清理孤儿媒体文件'));
        await tester.pump();
        await tester.tap(find.text('清理孤儿媒体文件'), warnIfMissed: false);
        await waitDialogAppeared('发现孤儿媒体文件');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(find.text('清理孤儿媒体文件'));
        await waitDialogAppeared('发现孤儿媒体文件');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        // 2) 连点“重导入默认区域标签/数据”只弹出单个确认框，取消后可再次打开
        await tester.ensureVisible(find.text('重导入默认区域标签/数据'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('重导入默认区域标签/数据'));
        await tester.pump();
        await tester.tap(find.text('重导入默认区域标签/数据'), warnIfMissed: false);
        await waitDialogAppeared('重导入默认区域标签/数据？');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(find.text('重导入默认区域标签/数据'));
        await waitDialogAppeared('重导入默认区域标签/数据？');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        // 3) 连点“批量选择删除”仅推入单次页面，返回后可再次打开
        await tester.ensureVisible(find.text('批量选择删除'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('批量选择删除'));
        await tester.pump();
        await tester.tap(find.text('批量选择删除'), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.byType(GrenadeSelectDeleteScreen), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.byType(GrenadeSelectDeleteScreen), findsNothing);
        expect(find.byType(SettingsScreen), findsOneWidget);

        await tester.tap(find.text('批量选择删除'));
        await tester.pumpAndSettle();
        expect(find.byType(GrenadeSelectDeleteScreen), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);

        // 4) 直接并发调用静态方法同样受 _runGuardedByContext 保护
        late BuildContext directCtx;
        late WidgetRef directRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Consumer(
                builder: (ctx, ref, _) {
                  directCtx = ctx;
                  directRef = ref;
                  return const Scaffold(body: SizedBox.shrink());
                },
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          SettingsDataActions.scanAndCleanupOrphanMediaFiles(
            context: directCtx,
            ref: directRef,
          ),
        );
        unawaited(
          SettingsDataActions.scanAndCleanupOrphanMediaFiles(
            context: directCtx,
            ref: directRef,
          ),
        );
        await waitDialogAppeared('发现孤儿媒体文件');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);

        unawaited(
          SettingsDataActions.initializeBuiltinAreaMetadataForAllMaps(
            context: directCtx,
            ref: directRef,
          ),
        );
        unawaited(
          SettingsDataActions.initializeBuiltinAreaMetadataForAllMaps(
            context: directCtx,
            ref: directRef,
          ),
        );
        await waitDialogAppeared('重导入默认区域标签/数据？');
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R19-S2 导入冲突弹窗与预览页同帧防穿透回归', () {
    testWidgets(
      'R19-S2-01: ImportConflictDialogs 在 Navigator.push<String> 父页中同帧连点不触发 TypeError 且不穿透弹出底层页',
      (tester) async {
        late BuildContext rootContext;
        late BuildContext previewContext;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  rootContext = ctx;
                  return const Center(child: Text('模拟根页面'));
                },
              ),
            ),
          ),
        );

        final previewRouteFuture = Navigator.of(rootContext).push<String>(
          MaterialPageRoute(
            builder: (ctx) {
              previewContext = ctx;
              return const Scaffold(
                body: Center(child: Text('模拟导入预览页')),
              );
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final noticeItem = GrenadePreviewItem(
          rawData: const {},
          uniqueId: 'r19-notice-1',
          title: '本地较新道具',
          type: GrenadeType.smoke,
          mapName: 'Mirage',
          layerName: 'Default',
          status: ImportStatus.skip,
          updatedAt: DateTime(2026, 1, 1),
        );
        final notice = ImportConflictNotice(newerLocalGrenades: [noticeItem]);
        final tagConflict = TagConflictItem(
          type: TagConflictType.semanticMatch,
          sharedTag: PackageTagData(
            tagUuid: 'r19-shared-tag',
            mapName: 'Mirage',
            name: '分享标签',
            dimension: TagDimension.area,
            colorValue: 0xFF2196F3,
            isSystem: false,
            updatedAt: 1700000000000,
          ),
          localTag: Tag(
            tagUuid: 'r19-local-tag',
            name: '本地标签',
            colorValue: 0xFFFF9800,
            dimension: TagDimension.area,
            mapId: 1,
          ),
        );
        final areaConflict = AreaConflictGroup(
          tagUuid: 'r19-area-tag',
          tagName: 'A区',
          mapName: 'Mirage',
          layers: const ['Default'],
        );

        Future<void> tapTwiceSameFrame(String label) async {
          final finder = find.text(label);
          await tester.tap(finder);
          await tester.tap(finder, warnIfMissed: false);
          await _waitDialogDismissed(tester);
        }

        // 1) showImportConflictNoticeDialog 取消与继续导入同帧连点
        final cancelNoticeFuture =
            showImportConflictNoticeDialog(previewContext, notice);
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('取消');
        expect(tester.takeException(), isNull);
        expect(await cancelNoticeFuture, isFalse);
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final confirmNoticeFuture =
            showImportConflictNoticeDialog(previewContext, notice);
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('继续导入');
        expect(tester.takeException(), isNull);
        expect(await confirmNoticeFuture, isTrue);
        expect(find.text('模拟导入预览页'), findsOneWidget);

        // 2) showImportTagConflictDialog 三按钮同帧连点
        final tagCancelFuture = showImportTagConflictDialog(
          previewContext,
          tagConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('取消导入');
        expect(tester.takeException(), isNull);
        expect(await tagCancelFuture, isNull);
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final tagLocalFuture = showImportTagConflictDialog(
          previewContext,
          tagConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('用本地');
        expect(tester.takeException(), isNull);
        expect(
          (await tagLocalFuture)?.resolution,
          ImportTagConflictResolution.local,
        );
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final tagSharedFuture = showImportTagConflictDialog(
          previewContext,
          tagConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('用分享');
        expect(tester.takeException(), isNull);
        expect(
          (await tagSharedFuture)?.resolution,
          ImportTagConflictResolution.shared,
        );
        expect(find.text('模拟导入预览页'), findsOneWidget);

        // 3) showImportAreaConflictDialog 三按钮同帧连点
        final areaCancelFuture = showImportAreaConflictDialog(
          previewContext,
          areaConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('取消导入');
        expect(tester.takeException(), isNull);
        expect(await areaCancelFuture, isNull);
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final areaLocalFuture = showImportAreaConflictDialog(
          previewContext,
          areaConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('本地保留');
        expect(tester.takeException(), isNull);
        expect(
          (await areaLocalFuture)?.resolution,
          ImportAreaConflictResolution.keepLocal,
        );
        expect(find.text('模拟导入预览页'), findsOneWidget);

        final areaSharedFuture = showImportAreaConflictDialog(
          previewContext,
          areaConflict,
          index: 1,
          total: 2,
        );
        await tester.pumpAndSettle();
        await tapTwiceSameFrame('分享覆盖');
        expect(tester.takeException(), isNull);
        expect(
          (await areaSharedFuture)?.resolution,
          ImportAreaConflictResolution.overwriteShared,
        );
        expect(find.text('模拟导入预览页'), findsOneWidget);

        Navigator.pop(previewContext, '导入完成');
        await tester.pumpAndSettle();
        expect(await previewRouteFuture, '导入完成');
        expect(find.text('模拟导入预览页'), findsNothing);
        expect(find.text('模拟根页面'), findsOneWidget);
      },
    );

    testWidgets(
      'R19-S2-02: ImportPreviewScreen 错误页返回按钮同帧连点仅退一层不穿透父页',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r19_s2_err_');
          isar = await _openTestIsar(
            tempDir,
            'r19_s2_err_${DateTime.now().microsecondsSinceEpoch}',
          );
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await _closeAndDeleteDir(tempDir, isar);
          });
        });

        late BuildContext rootContext;
        late BuildContext parentContext;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    rootContext = ctx;
                    return const Center(child: Text('模拟根页面'));
                  },
                ),
              ),
            ),
          ),
        );

        unawaited(
          Navigator.of(rootContext).push<void>(
            MaterialPageRoute(
              builder: (ctx) {
                parentContext = ctx;
                return const Scaffold(
                  body: Center(child: Text('模拟中间父页')),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('模拟中间父页'), findsOneWidget);

        final previewFuture = Navigator.of(parentContext).push<String>(
          MaterialPageRoute(
            builder: (_) => ImportPreviewScreen(
              filePath: p.join(tempDir.path, 'missing_r19_pkg.cs2pkg'),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('返回').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.text('返回'), findsOneWidget);
        expect(find.text('模拟中间父页'), findsNothing);

        await tester.tap(find.text('返回'));
        await tester.tap(find.text('返回'), warnIfMissed: false);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(await previewFuture, isNull);
        expect(find.byType(ImportPreviewScreen), findsNothing);
        expect(find.text('模拟中间父页'), findsOneWidget);
        expect(find.text('模拟根页面'), findsNothing);
      },
    );
  });

  group('R24-S6 摇杆底部弹窗防重入回归', () {
    testWidgets('R24-S6-04 showJoystickBottomSheet 退场动画期连点确认与取消各自仅触发一次回调',
        (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var confirmCalls = 0;
      var cancelCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  const Text('摇杆宿主页'),
                  ElevatedButton(
                    onPressed: () {
                      showJoystickBottomSheet(
                        context: ctx,
                        opacity: 0.9,
                        speedLevel: 2,
                        clusterName: 'A1烟',
                        onMove: (_) {},
                        onConfirm: () => confirmCalls++,
                        onCancel: () => cancelCalls++,
                      );
                    },
                    child: const Text('打开摇杆弹窗'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1) 确认按钮退场动画期连点仅触发一次 onConfirm 且不穿透宿主页
      await tester.tap(find.text('打开摇杆弹窗'));
      await tester.pumpAndSettle();
      expect(find.byType(JoystickBottomSheet), findsOneWidget);

      final confirmBtn = tester.widget<ElevatedButton>(
        find.descendant(
          of: find.byType(JoystickBottomSheet),
          matching: find.ancestor(
            of: find.text('确认'),
            matching: find.byType(ElevatedButton),
          ),
        ),
      );
      confirmBtn.onPressed!();
      await tester.pump(const Duration(milliseconds: 50));
      confirmBtn.onPressed!();
      await tester.tap(find.text('确认'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(confirmCalls, 1);
      expect(cancelCalls, 0);
      expect(find.byType(JoystickBottomSheet), findsNothing);
      expect(find.text('摇杆宿主页'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) 取消按钮退场动画期连点仅触发一次 onCancel 且不穿透宿主页
      await tester.tap(find.text('打开摇杆弹窗'));
      await tester.pumpAndSettle();
      expect(find.byType(JoystickBottomSheet), findsOneWidget);

      final cancelBtn = tester.widget<OutlinedButton>(
        find.descendant(
          of: find.byType(JoystickBottomSheet),
          matching: find.ancestor(
            of: find.text('取消'),
            matching: find.byType(OutlinedButton),
          ),
        ),
      );
      cancelBtn.onPressed!();
      await tester.pump(const Duration(milliseconds: 50));
      cancelBtn.onPressed!();
      await tester.tap(find.text('取消'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(confirmCalls, 1);
      expect(cancelCalls, 1);
      expect(find.byType(JoystickBottomSheet), findsNothing);
      expect(find.text('摇杆宿主页'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('R33-C4 编辑器加载遮罩锁死与视频错误退场重试回归', () {
    testWidgets(
        'C4-01-1 openDetailImageEditor 在真实 doneEditing 保存抛错时解除 LoadingDialog 遮罩、提示保存失败并支持取消或重试',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late File srcImage;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_c4_01_editor_');
        srcImage = File(p.join(tempDir.path, 'c4_sample.png'));
        await srcImage.writeAsBytes(_kValid1x1PngBytes);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.pump(const Duration(milliseconds: 200));
        if (LoadingDialog.instance.hasActiveOverlay) {
          LoadingDialog.instance.hide();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
        }
        await tester.runAsync(() async {
          for (var i = 0; i < 10; i++) {
            if (!await tempDir.exists()) return;
            try {
              await tempDir.delete(recursive: true);
              return;
            } catch (_) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
          }
          if (await tempDir.exists()) {
            try {
              await tempDir.delete(recursive: true);
            } catch (_) {}
          }
        });
      });

      var saveCalls = 0;
      var shouldFail = true;
      Future<void>? editorFuture;
      late BuildContext hostCtx;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return ElevatedButton(
                  onPressed: () {
                    editorFuture = openDetailImageEditor(
                      ctx,
                      file: srcImage,
                      onSave: (_) async {
                        saveCalls++;
                        if (shouldFail) {
                          throw StateError('模拟写盘失败');
                        }
                      },
                    );
                  },
                  child: const Text('打开C4编辑器'),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开C4编辑器'));
      await tester.pump();
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ProImageEditor), findsOneWidget);

      // 1) 首次点击完成触发真实 doneEditing 流程并抛错：不锁死 LoadingDialog、不关闭编辑器且提示保存失败
      await tester.tap(find.byIcon(Icons.done));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (saveCalls >= 1 && !LoadingDialog.instance.hasActiveOverlay) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 300));

      expect(saveCalls, 1);
      expect(LoadingDialog.instance.hasActiveOverlay, isFalse);
      expect(find.text('正在处理...'), findsNothing);
      expect(find.textContaining('保存失败'), findsOneWidget);
      expect(find.byType(ProImageEditor), findsOneWidget);

      // 2) 允许二次点击完成并成功保存关闭，验证 _isProcessingFinalImage 与 isSaving 均已复位
      shouldFail = false;
      await tester.tap(find.byIcon(Icons.done));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byType(ProImageEditor).evaluate().isEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 400));
      await editorFuture;

      expect(saveCalls, 2);
      expect(LoadingDialog.instance.hasActiveOverlay, isFalse);
      expect(find.byType(ProImageEditor), findsNothing);

      // 3) 再次打开后保存失败可直接点击取消按钮安全退场
      shouldFail = true;
      await tester.tap(find.text('打开C4编辑器'));
      await tester.pump();
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.done));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (saveCalls >= 3 && !LoadingDialog.instance.hasActiveOverlay) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ProImageEditor), findsOneWidget);

      await tester.tap(find.byTooltip('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      await editorFuture;
      expect(find.byType(ProImageEditor), findsNothing);
      expect(LoadingDialog.instance.hasActiveOverlay, isFalse);

      // 4) 即使全局 LoadingDialog 存在残留遮罩，直接触发 onImageEditingComplete 仍原样 rethrow 且不影响重试
      LoadingDialog.instance.show(
        hostCtx,
        configs: const ProImageEditorConfigs(),
      );
      await tester.pump();
      expect(LoadingDialog.instance.hasActiveOverlay, isTrue);

      shouldFail = true;
      editorFuture = openDetailImageEditor(
        hostCtx,
        file: srcImage,
        onSave: (_) async {
          saveCalls++;
          if (shouldFail) {
            throw StateError('模拟写盘失败');
          }
        },
      );
      await tester.pump();
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (find.byType(ProImageEditor).evaluate().isNotEmpty) break;
      }
      final editorWidget =
          tester.widget<ProImageEditor>(find.byType(ProImageEditor));
      await expectLater(
        editorWidget.callbacks.onImageEditingComplete!(
          Uint8List.fromList(_kValid1x1PngBytes),
        ),
        throwsStateError,
      );
      await tester.pump();
      expect(saveCalls, 4);
      expect(find.byType(ProImageEditor), findsOneWidget);

      shouldFail = false;
      await expectLater(
        editorWidget.callbacks.onImageEditingComplete!(
          Uint8List.fromList(_kValid1x1PngBytes),
        ),
        completes,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await editorFuture;
      expect(saveCalls, 5);
      expect(find.byType(ProImageEditor), findsNothing);

      LoadingDialog.instance.hide();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(LoadingDialog.instance.hasActiveOverlay, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'C4-01-2 editDetailStepImage 在写盘或写库抛错时清理未提交文件、回滚路径并解除 LoadingDialog',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      late Directory tempDir;
      late Isar realIsar;
      late Grenade grenade;
      late StepMedia media;
      late String origPath;

      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_c4_01_step_');
        realIsar = await _openTestIsar(
          tempDir,
          'c4_01_step_${DateTime.now().microsecondsSinceEpoch}',
        );
        origPath = p.join(tempDir.path, 'orig_c4_step.png');
        await File(origPath).writeAsBytes(_kValid1x1PngBytes);
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
        grenade = Grenade(
          title: 'C4编图异常雷',
          type: GrenadeType.smoke,
          xRatio: 0.3,
          yRatio: 0.3,
        );
        final step = GrenadeStep(title: '步骤', description: '', stepIndex: 0);
        media = StepMedia(localPath: origPath, type: MediaType.image);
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
          await realIsar.grenadeSteps.put(step);
          step.grenade.value = grenade;
          await step.grenade.save();
          grenade.steps.add(step);
          await grenade.steps.save();
          await realIsar.stepMedias.put(media);
          media.step.value = step;
          await media.step.save();
          step.medias.add(media);
          await step.medias.save();
        });
      });

      var throwWriteTxn = true;
      final wrappedIsar = _ThrowWriteTxnIsar(
        realIsar,
        shouldThrow: () => throwWriteTxn,
        directoryOverride: null,
      );
      final missingDirIsar = _ThrowWriteTxnIsar(
        realIsar,
        shouldThrow: () => false,
        directoryOverride: p.join(tempDir.path, 'non_existent_dir', 'nested'),
      );

      try {
        Future<bool>? editFuture;
        late BuildContext hostCtx;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const Scaffold(body: SizedBox.shrink());
              },
            ),
          ),
        );
        await tester.pump();

        Future<void> waitAndTapDone() async {
          for (var i = 0; i < 50; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            if (find.byIcon(Icons.done).evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.byIcon(Icons.done));
          await tester.pump();
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 40));
            if (find.textContaining('保存失败').evaluate().isNotEmpty &&
                !LoadingDialog.instance.hasActiveOverlay) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 300));
        }

        // 1) writeTxn 抛错：清理已写盘的临时 .jpg、回滚 localPath 并解除 LoadingDialog
        editFuture = editDetailStepImage(
          hostCtx,
          isar: wrappedIsar,
          grenade: grenade,
          media: media,
          onCommitted: () async {},
        );
        await waitAndTapDone();

        expect(LoadingDialog.instance.hasActiveOverlay, isFalse);
        expect(find.textContaining('保存失败'), findsOneWidget);
        expect(media.localPath, origPath);
        final leakedAfterTxn = await tester.runAsync(
          () async => tempDir
              .list()
              .where((e) => e.path.toLowerCase().endsWith('.jpg'))
              .toList(),
        );
        expect(leakedAfterTxn, isEmpty);

        await tester.tap(find.byTooltip('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(await editFuture, isFalse);

        // 2) writeAsBytes 写盘路径异常：不锁死 LoadingDialog、回滚 localPath 并安全取消
        throwWriteTxn = false;
        editFuture = editDetailStepImage(
          hostCtx,
          isar: missingDirIsar,
          grenade: grenade,
          media: media,
          onCommitted: () async {},
        );
        await waitAndTapDone();

        expect(LoadingDialog.instance.hasActiveOverlay, isFalse);
        expect(find.textContaining('保存失败'), findsOneWidget);
        expect(media.localPath, origPath);

        await tester.tap(find.byTooltip('取消'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
        expect(await editFuture, isFalse);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      }
    });

    testWidgets(
        'C4-02-1 InstantHideDesktopVideoControls 在全屏播放出错时保留 Escape 键盘退出与底部控制栏退出能力',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        debugDefaultTargetPlatformOverride = null;
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_c4_02_fs_');
        videoFile = File(p.join(tempDir.path, 'c4_fs_err.mp4'));
        await videoFile.writeAsBytes(const [1, 2, 3, 4]);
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

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: VideoPlayerWidget(file: videoFile),
            ),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);

      // 1) 进入全屏后播放中出错，点击底部控制栏 fullscreen_exit 按钮可正常退出全屏
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      fakePlatform.emitError(
        fakePlatform.createdPlayerIds.last,
        PlatformException(code: 'ERR_FS_BAR', message: '全屏解码中断'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('全屏解码中断'), findsOneWidget);
      expect(find.byType(DesktopVideoBottomBar), findsOneWidget);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(tester.takeException(), isNull);

      // 2) 点击重试恢复播放，再次进入全屏并起播（隐藏控件且焦点曾落在中心按钮），出错后按 Escape 退出全屏
      await tester.tap(find.text('重试'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      await tester.tap(find.byType(CenterPlayButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      fakePlatform.emitError(
        fakePlatform.createdPlayerIds.last,
        PlatformException(code: 'ERR_FS_ESC', message: 'ESC退出错误测试'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('ESC退出错误测试'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('C4-02-2 VideoPlayerWidget 初始化失败与播放中出错均显示原位重试并在重试后恢复正常播放',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final prevPlatform = VideoPlayerPlatform.instance;
      var failInitOnce = true;
      final fakePlatform = _FakeVideoPlayerPlatform()
        ..createErrorBuilder = (id, _) {
          if (failInitOnce) {
            failInitOnce = false;
            return PlatformException(code: 'INIT_FAIL', message: '初始化异常模拟');
          }
          return null;
        };
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        debugDefaultTargetPlatformOverride = null;
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_c4_02_retry_');
        videoFile = File(p.join(tempDir.path, 'c4_retry.mp4'));
        await videoFile.writeAsBytes(const [5, 6, 7, 8]);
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

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 220,
              child: VideoPlayerWidget(file: videoFile),
            ),
          ),
        ),
      );
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('重试').evaluate().isNotEmpty) break;
      }

      // 1) 初始化失败展示错误文案与原位重试按钮，点击重试后恢复正常 Chewie 播放器
      expect(find.textContaining('初始化异常模拟'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.byType(Chewie), findsNothing);

      await tester.tap(find.text('重试'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (find.byType(Chewie).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Chewie), findsOneWidget);
      expect(find.text('重试'), findsNothing);

      // 2) 非全屏播放中出错展示错误文案与重试按钮，再次点击重试后销毁旧实例并恢复播放
      final firstActivePlayerId = fakePlatform.createdPlayerIds.last;
      fakePlatform.emitError(
        firstActivePlayerId,
        PlatformException(code: 'RUNTIME_ERR', message: '播放中异常模拟'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.textContaining('播放中异常模拟'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 25));
        if (fakePlatform.createdPlayerIds.length >= 2 &&
            find.byType(Chewie).evaluate().isNotEmpty &&
            find.text('重试').evaluate().isEmpty) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 300));

      expect(fakePlatform.disposedPlayerIds, contains(firstActivePlayerId));
      expect(find.byType(Chewie), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('R37-C4-02 视频全屏过渡防重入与状态一致性回归', () {
    testWidgets(
        'R37-C4-02-1 VideoPlayerWidget 全屏 300ms 退场动画期内重入点击与 ESC 不状态反相且不叠压路由',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final prevPlatform = VideoPlayerPlatform.instance;
      final fakePlatform = _FakeVideoPlayerPlatform();
      VideoPlayerPlatform.instance = fakePlatform;
      addTearDown(() async {
        debugDefaultTargetPlatformOverride = null;
        VideoPlayerPlatform.instance = prevPlatform;
        await fakePlatform.closeAll();
      });

      late Directory tempDir;
      late File videoFile;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r37_c4_02_1_');
        videoFile = File(p.join(tempDir.path, 'c4_02_1.mp4'));
        await videoFile.writeAsBytes(const [1, 2, 3, 4]);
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

      final navKey = GlobalKey<NavigatorState>();
      final navObserver = _CountingNavigatorObserver();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          navigatorObservers: [navObserver],
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: VideoPlayerWidget(file: videoFile),
            ),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.byIcon(Icons.fullscreen).evaluate().isNotEmpty) break;
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);

      final chewieController =
          tester.widget<Chewie>(find.byType(Chewie)).controller;
      final pushesInitial = navObserver.pushedCount;

      // 1) 进入全屏并等待入场动画完成
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(chewieController.isFullScreen, isTrue);
      expect(navObserver.pushedCount, pushesInitial + 1);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 2) 点击退出全屏并停留在 300ms 退场动画期内，重入点击全屏按钮与按 Escape 均被拦截
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(InstantHideDesktopVideoControls), findsNWidgets(2));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      final inlineFsBtns = find.byIcon(Icons.fullscreen);
      if (inlineFsBtns.evaluate().isNotEmpty) {
        await tester.tap(inlineFsBtns.first, warnIfMissed: false);
        await tester.pump();
      }
      expect(navObserver.pushedCount, pushesInitial + 1);
      expect(chewieController.isFullScreen, isFalse);

      // 3) 退场动画彻底结束后状态归零，再次点击全屏可正常进入全屏且 Escape 有效
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isFalse);
      expect(find.byType(InstantHideDesktopVideoControls), findsOneWidget);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);

      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(chewieController.isFullScreen, isTrue);
      expect(navObserver.pushedCount, pushesInitial + 2);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 4) 全屏态按 Escape 退出，并在退场期内再按 Escape，等待结束后无残留且仍一致
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isFalse);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(navObserver.pushedCount, pushesInitial + 2);

      // 5) 绕过控件在退场期内直接调 toggleFullScreen()，routePageBuilder 自动拦截清理重复全屏路由
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      chewieController.toggleFullScreen();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 50));
      expect(chewieController.isFullScreen, isFalse);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'R37-C4-02-2 独立 InstantHideDesktopVideoControls 在入场/退场过渡期内锁定重入并保持状态一致',
        timeout: const Timeout(Duration(seconds: 30)), (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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
        if (chewieController.isFullScreen) {
          chewieController.exitFullScreen();
        }
        chewieController.dispose();
        await videoController.dispose();
      });

      final navKey = GlobalKey<NavigatorState>();
      final navObserver = _CountingNavigatorObserver();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          navigatorObservers: [navObserver],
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
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byIcon(Icons.fullscreen), findsOneWidget);

      final pushesInitial = navObserver.pushedCount;

      // 1) 点击全屏后在 80ms 入场动画期内按 Escape 或点退出全屏应被锁定，动画完成后仍处于全屏态
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isTrue);
      expect(navObserver.pushedCount, pushesInitial + 1);
      expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);

      // 2) 点击退出全屏后在 80ms 退场期内点击内联全屏按钮应被抑制，动画完成后正常退出
      await tester.tap(find.byIcon(Icons.fullscreen_exit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final inlineBtns = find.byIcon(Icons.fullscreen);
      if (inlineBtns.evaluate().isNotEmpty) {
        await tester.tap(inlineBtns.first, warnIfMissed: false);
        await tester.pump();
      }
      expect(navObserver.pushedCount, pushesInitial + 1);

      await tester.pump(const Duration(milliseconds: 350));
      expect(chewieController.isFullScreen, isFalse);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(find.byIcon(Icons.fullscreen_exit), findsNothing);

      // 3) 退场彻底完成后悬停唤出底栏，可再次正常进入全屏并由 Escape 退出
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byType(DesktopVideoBottomBar)));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.byIcon(Icons.fullscreen));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(chewieController.isFullScreen, isTrue);
      expect(navObserver.pushedCount, pushesInitial + 2);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(chewieController.isFullScreen, isFalse);
      expect(navKey.currentState!.canPop(), isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  group('R45-02 MapIcon 与 imageProviderFromPath 资源路径规范化回归', () {
    testWidgets('兼容反斜杠、大小写 assets/ 前缀与退化分支', (tester) async {
      // 1) 验证 resolveNormalizedAssetPath 与 imageProviderFromPath 对路径变体的规范化
      const svgCases = [
        'assets/icons/mirage_icon.svg',
        r'assets\icons\mirage_icon.svg',
        'Assets/icons/mirage_icon.svg',
        r'  Assets\icons\mirage_icon.svg  ',
      ];
      for (final rawPath in svgCases) {
        expect(
          resolveNormalizedAssetPath(rawPath),
          'assets/icons/mirage_icon.svg',
        );
        final provider = imageProviderFromPath(rawPath);
        expect(provider, isA<AssetImage>());
        expect((provider! as AssetImage).assetName,
            'assets/icons/mirage_icon.svg');
      }

      const pngPath = r'ASSETS\maps\mirage.png';
      expect(resolveNormalizedAssetPath(pngPath), 'assets/maps/mirage.png');
      final pngProvider = imageProviderFromPath(pngPath);
      expect(pngProvider, isA<AssetImage>());
      expect((pngProvider! as AssetImage).assetName, 'assets/maps/mirage.png');

      // 2) 非资源路径与空路径不得误判为 AssetImage
      expect(resolveNormalizedAssetPath(''), isNull);
      expect(resolveNormalizedAssetPath('   '), isNull);
      expect(resolveNormalizedAssetPath(r'C:\assets\mirage.png'), isNull);
      expect(resolveNormalizedAssetPath('assets2/mirage.png'), isNull);
      expect(imageProviderFromPath(''), isNull);
      expect(imageProviderFromPath('   '), isNull);
      expect(imageProviderFromPath(r'C:\nonexistent_r45\mirage.png'), isNull);

      Future<void> waitForAssetRender() async {
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          if (find.byIcon(Icons.map_outlined).evaluate().isEmpty) {
            break;
          }
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          });
          await tester.pump();
        }
      }

      // 3) 验证 MapIcon 对正常与变体 SVG 资源路径均走 SvgPicture.asset 且不退化为 Icons.map_outlined
      for (final svgPath in svgCases) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: MapIcon(path: svgPath, size: 32)),
          ),
        );
        await waitForAssetRender();

        final svgFinder = find.byType(SvgPicture);
        expect(svgFinder, findsOneWidget);
        final svgWidget = tester.widget<SvgPicture>(svgFinder);
        expect(svgWidget.bytesLoader, isA<SvgAssetLoader>());
        expect(
          (svgWidget.bytesLoader as SvgAssetLoader).assetName,
          'assets/icons/mirage_icon.svg',
        );
        expect(find.byIcon(Icons.map_outlined), findsNothing);
      }

      // 4) 验证 MapIcon 对大写反斜杠 PNG 资源走 Image.asset 且规范化 assetName
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: MapIcon(path: pngPath, size: 32)),
        ),
      );
      await waitForAssetRender();

      final imageFinder = find.byType(Image);
      expect(imageFinder, findsOneWidget);
      final imageWidget = tester.widget<Image>(imageFinder);
      expect(imageWidget.image, isA<AssetImage>());
      expect(
        (imageWidget.image as AssetImage).assetName,
        'assets/maps/mirage.png',
      );
      expect(find.byIcon(Icons.map_outlined), findsNothing);

      // 5) 验证空路径与不存在的本地文件仍退化为 Icons.map_outlined
      for (final invalidPath in [
        '',
        '   ',
        r'C:\nonexistent_r45\missing.svg'
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: MapIcon(path: invalidPath, size: 32)),
          ),
        );
        await tester.pump();
        expect(find.byIcon(Icons.map_outlined), findsOneWidget);
        expect(find.byType(SvgPicture), findsNothing);
        expect(find.byType(Image), findsNothing);
      }

      expect(tester.takeException(), isNull);
    });
  });

  group('R50 悬浮窗快照占位过滤与懒创建默认收藏夹回归', () {
    test('R50-Bug6 OverlayMapSnapshot.fromIsar 跳过非穿点零长度未设投掷点占位道具', () async {
      final tempDir = await Directory.systemTemp.createTemp('gh_r50_snapshot_');
      final isar = await _openTestIsar(
        tempDir,
        'r50_snapshot_${DateTime.now().microsecondsSinceEpoch}',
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
      final layer = MapLayer(
        name: 'Default',
        assetPath: 'assets/maps/mirage.png',
        sortOrder: 0,
      );
      final placeholderSmoke = Grenade(
        title: '占位烟',
        type: GrenadeType.smoke,
        xRatio: 0.4,
        yRatio: 0.5,
      )
        ..impactXRatio = 0.4
        ..impactYRatio = 0.5;
      final realSmoke = Grenade(
        title: '真实烟',
        type: GrenadeType.smoke,
        xRatio: 0.2,
        yRatio: 0.3,
      )
        ..impactXRatio = 0.6
        ..impactYRatio = 0.7;
      final noImpactFlash = Grenade(
        title: '无爆点闪',
        type: GrenadeType.flash,
        xRatio: 0.15,
        yRatio: 0.25,
      );
      final zeroWallbang = Grenade(
        title: '穿点不跳过',
        type: GrenadeType.wallbang,
        xRatio: 0.35,
        yRatio: 0.35,
      )
        ..impactXRatio = 0.35
        ..impactYRatio = 0.35;

      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        layer.map.value = map;
        await layer.map.save();
        map.layers.add(layer);
        await map.layers.save();
        await isar.grenades.putAll(
          [placeholderSmoke, realSmoke, noImpactFlash, zeroWallbang],
        );
        for (final g in [
          placeholderSmoke,
          realSmoke,
          noImpactFlash,
          zeroWallbang,
        ]) {
          g.layer.value = layer;
          await g.layer.save();
        }
        layer.grenades.addAll(
          [placeholderSmoke, realSmoke, noImpactFlash, zeroWallbang],
        );
        await layer.grenades.save();
      });

      final snapshot = OverlayMapSnapshot.fromIsar(map, layer);
      expect(
        snapshot.grenades.map((g) => g.id).toSet(),
        equals({realSmoke.id, noImpactFlash.id, zeroWallbang.id}),
      );
    });

    testWidgets(
        'R50-Bug8 showFavoriteFolderPickerDialog 取消零落库、新建自动选中、点确定才落库默认夹',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int mapAId;
      late int mapBId;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('gh_r50_bug8_');
        realIsar = await _openTestIsar(
          tempDir,
          'r50_bug8_${DateTime.now().microsecondsSinceEpoch}',
        );
        final mapA = GameMap(name: 'Mirage', backgroundPath: '');
        final mapB = GameMap(name: 'Inferno', backgroundPath: '');
        await realIsar.writeTxn(() async {
          await realIsar.gameMaps.putAll([mapA, mapB]);
        });
        mapAId = mapA.id;
        mapBId = mapB.id;
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() async {
          if (realIsar.isOpen) {
            await realIsar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });
      });

      final folderService = FavoriteFolderService(realIsar);
      int? pickedA = -999;
      int? pickedB = -999;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () async {
                      pickedA =
                          await detail_dialogs.showFavoriteFolderPickerDialog(
                        ctx,
                        folderService: folderService,
                        mapId: mapAId,
                      );
                    },
                    child: const Text('选夹A'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      pickedB =
                          await detail_dialogs.showFavoriteFolderPickerDialog(
                        ctx,
                        folderService: folderService,
                        mapId: mapBId,
                      );
                    },
                    child: const Text('选夹B'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1) 空夹直接点取消：库内不生成任何收藏夹
      await tester.tap(find.text('选夹A'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(
          find.text(FavoriteFolderService.defaultFolderName), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(pickedA, isNull);
      expect(
        realIsar.favoriteFolders.filter().mapIdEqualTo(mapAId).countSync(),
        0,
      );

      // 2) 空夹弹窗内新建自定义夹并确认：仅落库自定义夹，不附带创建默认夹
      await tester.tap(find.text('选夹A'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('新建收藏夹'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '专属夹');
      await tester.tap(find.text('创建'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('输入收藏夹名称').evaluate().isEmpty &&
            find.text('专属夹').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();
      expect(find.text(FavoriteFolderService.defaultFolderName), findsNothing);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      final mapAFolders =
          realIsar.favoriteFolders.filter().mapIdEqualTo(mapAId).findAllSync();
      expect(mapAFolders, hasLength(1));
      expect(mapAFolders.single.name, '专属夹');
      expect(pickedA, mapAFolders.single.id);

      // 3) 空夹选中虚拟默认项并点确定：此时落库默认收藏夹并返回其真实 ID
      await tester.tap(find.text('选夹B'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('选择收藏夹').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('选择收藏夹').evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
      final mapBFolders =
          realIsar.favoriteFolders.filter().mapIdEqualTo(mapBId).findAllSync();
      expect(mapBFolders, hasLength(1));
      expect(mapBFolders.single.name, FavoriteFolderService.defaultFolderName);
      expect(pickedB, mapBFolders.single.id);
      expect(tester.takeException(), isNull);
    });
  });

  group('R53 收藏夹时间戳单调性与旧墓碑清理回归', () {
    test('R53-C1-1: 时钟超前下 renameFolder、deleteFolder 与收藏状态变更时间戳严格单调不倒退',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r53_c1_monotonic_');
      final isar = await _openTestIsar(
        tempDir,
        'r53_c1_monotonic_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() => _closeAndDeleteDir(tempDir, isar));

      final map = GameMap(name: 'Mirage', backgroundPath: '');
      final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
      await isar.writeTxn(() async {
        await isar.gameMaps.put(map);
        await isar.mapLayers.put(layer);
        map.layers.add(layer);
        await map.layers.save();
      });

      final folderService = FavoriteFolderService(isar);
      final futureBase = DateTime.now().add(const Duration(days: 2));
      final futureFolder = await folderService.createFolder(
        map.id,
        '未来战术夹',
        timestamp: futureBase,
      );
      final grenade = Grenade(
        title: '未来烟雾弹',
        type: GrenadeType.smoke,
        xRatio: 0.25,
        yRatio: 0.35,
        isFavorite: true,
        favoriteFolderId: futureFolder.id,
        created: futureBase,
        updated: futureBase,
        hasLocalEdits: false,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(grenade);
        grenade.layer.value = layer;
        await grenade.layer.save();
      });

      // 时钟回拨场景下改名应推进夹与关联道具时间戳，同时保持 hasLocalEdits 置位
      await folderService.renameFolder(futureFolder.id, '迁入战术夹');
      final renamedFolder = await isar.favoriteFolders.get(futureFolder.id);
      final renamedGrenade = await isar.grenades.get(grenade.id);
      expect(renamedFolder, isNotNull);
      expect(renamedGrenade, isNotNull);
      expect(
        renamedFolder!.updatedAt.millisecondsSinceEpoch,
        greaterThan(futureBase.millisecondsSinceEpoch),
      );
      expect(
        renamedGrenade!.updatedAt.millisecondsSinceEpoch,
        greaterThan(futureBase.millisecondsSinceEpoch),
      );
      expect(renamedGrenade.hasLocalEdits, isTrue);

      final renameTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      );
      final oldRenameTombstone = renameTombstones.values.singleWhere(
        (e) => e.entityKey == 'mirage|未来战术夹',
      );
      expect(
        oldRenameTombstone.deletedAt,
        greaterThan(futureBase.millisecondsSinceEpoch),
      );
      expect(
        renamedFolder.updatedAt.millisecondsSinceEpoch,
        greaterThan(oldRenameTombstone.deletedAt),
      );

      // 道具被标记更超前时间后取消收藏与再收藏均严格单调递增
      final furtherFuture = DateTime.now().add(const Duration(days: 5));
      await isar.writeTxn(() async {
        final g = await isar.grenades.get(grenade.id);
        g!.updatedAt = furtherFuture;
        await isar.grenades.put(g);
      });
      await folderService.setFavorite(grenade.id, favorite: false);
      final afterUnfavorite = await isar.grenades.get(grenade.id);
      expect(
        afterUnfavorite!.updatedAt.millisecondsSinceEpoch,
        greaterThan(furtherFuture.millisecondsSinceEpoch),
      );

      await folderService.setFavorite(
        grenade.id,
        favorite: true,
        folderId: futureFolder.id,
      );
      final afterRefavorite = await isar.grenades.get(grenade.id);
      expect(
        afterRefavorite!.updatedAt.millisecondsSinceEpoch,
        greaterThan(afterUnfavorite.updatedAt.millisecondsSinceEpoch),
      );

      // 删夹时若同键已存在未来旧墓碑或夹自身处于未来时间，新 deletedAt 严格大于二者
      final futureDeleteFolderTime =
          DateTime.now().add(const Duration(days: 6));
      final futureOldTombstoneMs =
          DateTime.now().add(const Duration(days: 7)).millisecondsSinceEpoch;
      final folderToDelete = await folderService.createFolder(
        map.id,
        '待删未来夹',
        timestamp: futureDeleteFolderTime,
      );
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|待删未来夹',
          mapName: 'Mirage',
          deletedAt: futureOldTombstoneMs,
          payload: const {'name': '待删未来夹', 'nameKey': '待删未来夹'},
        ),
      ]);

      await folderService.deleteFolder(
        folderToDelete.id,
        FavoriteFolderDeleteStrategy.unfavorite,
      );
      final allTombstones = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      );
      final deletedEntry = allTombstones.values.singleWhere(
        (e) => e.entityKey == 'mirage|待删未来夹',
      );
      expect(
        deletedEntry.deletedAt,
        greaterThan(futureDeleteFolderTime.millisecondsSinceEpoch),
      );
      expect(deletedEntry.deletedAt, greaterThan(futureOldTombstoneMs));
    });

    test(
        'R53-C1-2: createFolder、getOrCreateDefaultFolder 与 renameFolder 清理旧墓碑且防同毫秒自杀与往返断链',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r53_c1_tombstone_');
      final isar = await _openTestIsar(
        tempDir,
        'r53_c1_tombstone_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() => _closeAndDeleteDir(tempDir, isar));

      final mirage = GameMap(name: 'Mirage', backgroundPath: '');
      final inferno = GameMap(name: 'Inferno', backgroundPath: '');
      await isar.writeTxn(() async {
        await isar.gameMaps.putAll([mirage, inferno]);
      });

      final folderService = FavoriteFolderService(isar);
      final baseMs = DateTime.now()
          .add(const Duration(minutes: 10))
          .millisecondsSinceEpoch;
      final defaultKey = folderService
          .normalizeFolderName(FavoriteFolderService.defaultFolderName);

      // 预置同地图旧墓碑与跨地图同名墓碑，验证仅清理本图目标键且时间戳严格大于旧墓碑
      await LanSyncLocalStore().upsertEntityTombstones([
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|战术夹',
          mapName: 'Mirage',
          deletedAt: baseMs,
          payload: const {'name': '战术夹', 'nameKey': '战术夹'},
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'inferno|战术夹',
          mapName: 'Inferno',
          deletedAt: baseMs,
          payload: const {'name': '战术夹', 'nameKey': '战术夹'},
        ),
        LanSyncEntityTombstoneEntry(
          entityType: LanSyncEntityTombstoneType.favoriteFolder,
          entityKey: 'mirage|$defaultKey',
          mapName: 'Mirage',
          deletedAt: baseMs + 50,
          payload: {
            'name': FavoriteFolderService.defaultFolderName,
            'nameKey': defaultKey,
          },
        ),
      ]);

      final recreated = await folderService.createFolder(
        mirage.id,
        '战术夹',
        timestamp: DateTime.fromMillisecondsSinceEpoch(baseMs),
      );
      expect(recreated.updatedAt.millisecondsSinceEpoch, greaterThan(baseMs));

      final createdDefault = await folderService.getOrCreateDefaultFolder(
        mirage.id,
        timestamp: DateTime.fromMillisecondsSinceEpoch(baseMs + 50),
      );
      expect(
        createdDefault.updatedAt.millisecondsSinceEpoch,
        greaterThan(baseMs + 50),
      );

      final afterCreateTombstones =
          await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
      );
      expect(
        afterCreateTombstones.values.where((e) => e.mapName == 'Mirage'),
        isEmpty,
      );
      expect(
        afterCreateTombstones.values.where(
            (e) => e.mapName == 'Inferno' && e.entityKey == 'inferno|战术夹'),
        hasLength(1),
      );

      // 连续 A -> B -> A 往返改名：清理 A 旧墓碑，且满足 tA2 > tB_tomb > tB1 > tA_tomb > tA0
      final tA0 = DateTime.now().add(const Duration(minutes: 20));
      final roundTripFolder = await folderService.createFolder(
        mirage.id,
        'FolderA',
        timestamp: tA0,
      );
      await folderService.renameFolder(roundTripFolder.id, 'FolderB');
      final atB = await isar.favoriteFolders.get(roundTripFolder.id);
      final tombAfterAB = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
        mapKeys: const ['Mirage'],
      );
      final tombA = tombAfterAB.values.singleWhere(
        (e) => e.entityKey == 'mirage|foldera',
      );
      expect(tombA.deletedAt, greaterThan(tA0.millisecondsSinceEpoch));
      expect(
          atB!.updatedAt.millisecondsSinceEpoch, greaterThan(tombA.deletedAt));

      await folderService.renameFolder(roundTripFolder.id, 'FolderA');
      final backAtA = await isar.favoriteFolders.get(roundTripFolder.id);
      final tombAfterBA = await LanSyncLocalStore().loadEntityTombstones(
        entityTypes: const [LanSyncEntityTombstoneType.favoriteFolder],
        mapKeys: const ['Mirage'],
      );
      expect(
        tombAfterBA.values.where((e) => e.entityKey == 'mirage|foldera'),
        isEmpty,
      );
      final tombB = tombAfterBA.values.singleWhere(
        (e) => e.entityKey == 'mirage|folderb',
      );
      expect(
          tombB.deletedAt, greaterThan(atB.updatedAt.millisecondsSinceEpoch));
      expect(
        backAtA!.updatedAt.millisecondsSinceEpoch,
        greaterThan(tombB.deletedAt),
      );
    });
  });

  group('R56 ImportScreen 导航与非栈顶防重入守卫回归', () {
    testWidgets(
      'R56 ImportScreen 处于导航中或非栈顶子页面时拦截文件选择器与 URL 提交下载',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r56_import_');
          isar = await _openTestIsar(
            tempDir,
            'r56_import_${DateTime.now().microsecondsSinceEpoch}',
          );
        });

        FilePicker? prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {}
        final countingPicker = _DelayedUiFilePicker();
        FilePicker.platform = countingPicker;

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);

        addTearDown(() async {
          tester.view.reset();
          countingPicker.complete(null);
          FilePicker.platform = prevPicker ?? FilePickerWindows();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        var urlDownloadHits = 0;
        final httpClient = _ErrorCloudHttpClient(
          onRequest: (url) {
            if (url.toString().contains('r56-guard-test.cs2pkg')) {
              urlDownloadHits++;
            }
          },
        );
        final navObserver = _CountingNavigatorObserver();

        await HttpOverrides.runZoned(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                navigatorObservers: [navObserver],
                home: const ImportScreen(),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 15; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }

          final importScreenFinder =
              find.byType(ImportScreen, skipOffstage: false);
          final pickButtonFinder = find.descendant(
            of: importScreenFinder,
            matching: find.ancestor(
              of: find.text('选择文件', skipOffstage: false),
              matching: find.byWidgetPredicate(
                (w) => w is ElevatedButton,
                skipOffstage: false,
              ),
            ),
            skipOffstage: false,
          );
          final importButtonFinder = find.descendant(
            of: importScreenFinder,
            matching: find.ancestor(
              of: find.text('导入', skipOffstage: false),
              matching: find.byWidgetPredicate(
                (w) => w is ElevatedButton,
                skipOffstage: false,
              ),
            ),
            skipOffstage: false,
          );
          final urlFieldFinder = find.descendant(
            of: importScreenFinder,
            matching: find.byType(TextField, skipOffstage: false),
            skipOffstage: false,
          );

          await tester.enterText(
            urlFieldFinder,
            'https://example.com/r56-guard-test.cs2pkg',
          );
          await tester.pump();

          expect(tester.widget<ElevatedButton>(pickButtonFinder).onPressed,
              isNotNull);
          expect(tester.widget<ElevatedButton>(importButtonFinder).onPressed,
              isNotNull);
          expect(
              tester.widget<TextField>(urlFieldFinder).onSubmitted, isNotNull);

          // 1) _isNavigating 期间禁用选择文件、导入按钮与 URL onSubmitted
          await tester.tap(find.text('浏览在线道具库'));
          await tester.pump();
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pump();

          expect(
            tester.widget<ElevatedButton>(pickButtonFinder).onPressed,
            isNull,
          );
          expect(
            tester.widget<ElevatedButton>(importButtonFinder).onPressed,
            isNull,
          );
          expect(
            tester.widget<TextField>(urlFieldFinder).onSubmitted,
            isNull,
          );
          expect(countingPicker.pickCount, 0);
          expect(urlDownloadHits, 0);

          await tester.pump(const Duration(milliseconds: 350));
          expect(navObserver.pushedCount, 1);
          expect(find.byType(CloudPackagesScreen), findsOneWidget);
          expect(countingPicker.pickCount, 0);
          expect(urlDownloadHits, 0);

          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump(const Duration(milliseconds: 250));
          for (var i = 0; i < 20; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(find.byType(CloudPackagesScreen), findsNothing);
          expect(tester.widget<ElevatedButton>(pickButtonFinder).onPressed,
              isNotNull);
          expect(tester.widget<ElevatedButton>(importButtonFinder).onPressed,
              isNotNull);
          expect(
              tester.widget<TextField>(urlFieldFinder).onSubmitted, isNotNull);

          // 2) 非栈顶(!isCurrent 且 _isNavigating==false) 时由入口守卫直接拦截
          final importContext = tester.element(find.byType(ImportScreen));
          Navigator.of(importContext).push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('R56SubPage')),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();
          expect(find.text('R56SubPage'), findsOneWidget);

          final bgUrlField = tester.widget<TextField>(urlFieldFinder);
          final bgPickBtn = tester.widget<ElevatedButton>(pickButtonFinder);
          final bgImportBtn = tester.widget<ElevatedButton>(importButtonFinder);
          bgUrlField.onSubmitted
              ?.call('https://example.com/r56-guard-test.cs2pkg');
          await tester.testTextInput.receiveAction(TextInputAction.done);
          bgPickBtn.onPressed?.call();
          bgImportBtn.onPressed?.call();
          await tester.pump();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump();

          expect(countingPicker.pickCount, 0);
          expect(urlDownloadHits, 0);
          expect(find.text('R56SubPage'), findsOneWidget);
          expect(find.byType(ImportPreviewScreen), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }, createHttpClient: (_) => httpClient);
      },
    );
  });

  group('R58 数据页异步退场、并发与非栈顶守卫回归', () {
    testWidgets(
      'R58-03 ImportPreviewScreen 异步退场与关库时拦截穿透写库且 _loadPreview 关库静默退出',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r58_03_');
          isar = await _openTestIsar(
            tempDir,
            'r58_03_${DateTime.now().microsecondsSinceEpoch}',
          );
          final map = GameMap(name: 'Mirage', backgroundPath: '', iconPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final tag = Tag(
            name: 'R58无冲突标签',
            colorValue: 0xFF2196F3,
            dimension: TagDimension.custom,
            mapId: 1,
            tagUuid: 'r58-03-tag-uuid',
            groupName: '自定义',
            isSystem: false,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            tag.mapId = map.id;
            isar.tags.putSync(tag);
          });
        });

        final pkgPath = p.join(tempDir.path, 'r58_03.cs2pkg');
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await tester.runAsync(() async {
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: p.join(tempDir.path, 'stage_03'),
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': lanSyncSchemaVersion,
                'packageType': packageTypeLanSync,
                'tags': [
                  {
                    'tagUuid': 'r58-03-tag-uuid',
                    'mapName': 'Mirage',
                    'name': 'R58无冲突标签',
                    'dimension': TagDimension.custom,
                    'colorValue': 0xFF2196F3,
                    'groupName': '自定义',
                    'isSystem': false,
                    'updatedAt': nowMs - 1000,
                  },
                ],
                'grenades': [
                  {
                    'uniqueId': 'r58-03-grenade',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': 'R58-03 烟雾弹',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'x': 0.4,
                    'y': 0.5,
                    'updatedAt': nowMs,
                    'tagUuids': ['r58-03-tag-uuid'],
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

        var armTagsGate = false;
        final tagsGateEntered = Completer<void>();
        final tagsGateRelease = Completer<void>();
        final proxyIsar = _R58GateIsar(
          isar,
          onTagsFindAll: () async {
            if (!armTagsGate) return;
            if (!tagsGateEntered.isCompleted) {
              tagsGateEntered.complete();
            }
            await tagsGateRelease.future;
          },
        );

        addTearDown(() async {
          if (!tagsGateRelease.isCompleted) {
            tagsGateRelease.complete();
          }
          tester.view.reset();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        late BuildContext rootContext;
        late BuildContext previewContext;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(proxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) {
                    rootContext = ctx;
                    return const Center(child: Text('R58Root'));
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        unawaited(
          Navigator.of(rootContext).push<String>(
            MaterialPageRoute(
              builder: (ctx) {
                previewContext = ctx;
                return ImportPreviewScreen(
                  filePath: pkgPath,
                  importMode: ImportPackageMode.lanSync,
                );
              },
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('R58-03 烟雾弹').evaluate().isNotEmpty) break;
        }
        await tester.pumpAndSettle();
        expect(find.text('R58-03 烟雾弹'), findsOneWidget);

        armTagsGate = true;
        await tester.tap(find.textContaining('确认导入'));
        await tester.pump();
        for (var i = 0; i < 40 && !tagsGateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(tagsGateEntered.isCompleted, isTrue);

        // 在异步收集冲突无冲突分支悬停期间退场，释放后不得穿透写入数据库
        Navigator.of(previewContext).pop();
        await tester.pump();
        tagsGateRelease.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();

        expect(proxyIsar.writeTxnCount, 0);
        expect(isar.grenades.where().countSync(), 0);
        expect(find.byType(ImportPreviewScreen), findsNothing);

        // 场景 2：_loadPreview 期间关库应静默退出，不触发 onPreviewFailed 也不显示包损坏文案
        final loadGateEntered = Completer<void>();
        final loadGateRelease = Completer<void>();
        final loadProxyIsar = _R58GateIsar(
          isar,
          onTagsFindAll: () async {
            if (!loadGateEntered.isCompleted) {
              loadGateEntered.complete();
            }
            await loadGateRelease.future;
          },
        );
        addTearDown(() {
          if (!loadGateRelease.isCompleted) {
            loadGateRelease.complete();
          }
        });

        final failedMessages = <String>[];
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(loadProxyIsar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: ImportPreviewScreen(
                filePath: pkgPath,
                importMode: ImportPackageMode.lanSync,
                onPreviewFailed: failedMessages.add,
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40 && !loadGateEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(loadGateEntered.isCompleted, isTrue);

        await tester.runAsync(() => isar.close());
        loadGateRelease.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();

        expect(failedMessages, isEmpty);
        expect(find.textContaining('无法解析道具包'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R58-04 GrenadeSelectDeleteScreen 预览期间禁用勾选全选批删、非栈顶拦截及批删关库钩子保护',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        final prevDesktop = SettingsService.debugIsDesktopOverride;
        final prevExternalReleaser = MediaHandleService.externalReleaser;
        final prevWindowService = globalWindowService;
        SettingsService.debugIsDesktopOverride = true;

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r58_04_');
          isar = await _openTestIsar(
            tempDir,
            'r58_04_${DateTime.now().microsecondsSinceEpoch}',
          );
          final imgFile = File(p.join(tempDir.path, 'r58_04_step.png'));
          await imgFile.writeAsBytes(_kValid1x1PngBytes, flush: true);
          final map = GameMap(name: 'Mirage', backgroundPath: '', iconPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g1 = Grenade(
            title: 'R58删除烟1',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.2,
            yRatio: 0.3,
            uniqueId: 'r58-04-g1',
          );
          final g2 = Grenade(
            title: 'R58删除闪2',
            type: GrenadeType.flash,
            team: TeamType.ct,
            xRatio: 0.6,
            yRatio: 0.7,
            uniqueId: 'r58-04-g2',
          );
          final step =
              GrenadeStep(title: '步骤', description: '投掷', stepIndex: 0);
          final media = StepMedia(
            localPath: imgFile.path,
            type: MediaType.image,
            sortOrder: 0,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putAllSync([g1, g2]);
            g1.layer.value = layer;
            g2.layer.value = layer;
            g1.layer.saveSync();
            g2.layer.saveSync();
            isar.grenadeSteps.putSync(step);
            step.grenade.value = g1;
            step.grenade.saveSync();
            g1.steps.add(step);
            g1.steps.saveSync();
            isar.stepMedias.putSync(media);
            media.step.value = step;
            media.step.saveSync();
            step.medias.add(media);
            step.medias.saveSync();
          });
        });

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        const winChannel = MethodChannel('window_manager');
        const trayChannel = MethodChannel('tray_manager');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, (call) async => true);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, (call) async => true);

        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        final windowService = WindowService(settings);
        globalWindowService = windowService;

        final releaseEntered = Completer<void>();
        final releaseGate = Completer<void>();
        addTearDown(() async {
          if (!releaseGate.isCompleted) {
            releaseGate.complete();
          }
          tester.view.reset();
          SettingsService.debugIsDesktopOverride = prevDesktop;
          MediaHandleService.externalReleaser = prevExternalReleaser;
          globalWindowService = prevWindowService;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(winChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(trayChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await windowService.dispose();
            await _closeAndDeleteDir(tempDir, isar);
          });
        });

        final navObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
              navigatorObservers: [navObserver],
              home: const GrenadeSelectDeleteScreen(),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          final dropdownFinder = find.byType(DropdownButton<GameMap>);
          if (dropdownFinder.evaluate().isNotEmpty &&
              (tester
                      .widget<DropdownButton<GameMap>>(dropdownFinder)
                      .items
                      ?.isNotEmpty ??
                  false)) {
            break;
          }
        }

        await tester.tap(find.byType(DropdownButtonFormField<GameMap>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Mirage').last);
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('R58删除烟1').evaluate().isNotEmpty) break;
        }
        expect(find.text('R58删除烟1'), findsOneWidget);

        // 先勾选 1 项，再打开预览：预览期间 _isOpeningPreview 纳入 isBusy，禁用全选/批删/列表交互
        await tester.tap(find.text('R58删除烟1'));
        await tester.pump();
        expect(find.text('删除选中 (1)'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.visibility_outlined).first);
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        final selectAllBtnFinder = find.ancestor(
          of: find.text('全选', skipOffstage: false),
          matching: find.byWidgetPredicate(
            (w) => w is TextButton,
            skipOffstage: false,
          ),
        );
        final deleteBtnFinder = find.ancestor(
          of: find.text('删除选中 (1)', skipOffstage: false),
          matching: find.byWidgetPredicate(
            (w) => w is ElevatedButton,
            skipOffstage: false,
          ),
        );
        expect(
          tester.widget<TextButton>(selectAllBtnFinder).onPressed,
          isNull,
        );
        expect(
          tester.widget<ElevatedButton>(deleteBtnFinder).onPressed,
          isNull,
        );

        final bgItem = tester.widget<SelectableGrenadeListItem>(
          find.byType(SelectableGrenadeListItem, skipOffstage: false).last,
        );
        bgItem.onChanged(true);
        bgItem.onPreview();
        await tester.pump();
        expect(find.text('删除选中 (1)', skipOffstage: false), findsOneWidget);
        expect(find.byType(GrenadeDetailScreen), findsOneWidget);

        await tester.pageBack();
        await tester.pump();
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 30));
          if (find.byType(GrenadeDetailScreen).evaluate().isEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 路由非栈顶时，直接调用回调同样被 isCurrent 守卫拦截
        final deleteScreenCtx =
            tester.element(find.byType(GrenadeSelectDeleteScreen));
        unawaited(
          Navigator.of(deleteScreenCtx).push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('R58DeleteCover')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('R58DeleteCover'), findsOneWidget);

        final pushedBeforeBgCall = navObserver.pushedCount;
        final bgSelectAllBtn = tester.widget<TextButton>(selectAllBtnFinder);
        final bgDeleteBtn = tester.widget<ElevatedButton>(deleteBtnFinder);
        final bgListItem = tester.widget<SelectableGrenadeListItem>(
          find.byType(SelectableGrenadeListItem, skipOffstage: false).last,
        );
        bgSelectAllBtn.onPressed?.call();
        bgListItem.onChanged(true);
        bgListItem.onPreview();
        bgDeleteBtn.onPressed?.call();
        await tester.pump();
        expect(find.text('确认删除'), findsNothing);
        expect(find.text('删除选中 (1)', skipOffstage: false), findsOneWidget);
        expect(navObserver.pushedCount, pushedBeforeBgCall);

        Navigator.of(tester.element(find.text('R58DeleteCover'))).pop();
        await tester.pumpAndSettle();

        // 批删触发 deleteGrenades 时受 beforeCloseDatabaseHook 保护，且关库后安全收口不弹错误条
        var closeDbCalls = 0;
        windowService.onCloseDatabase = () async {
          closeDbCalls++;
        };
        MediaHandleService.externalReleaser = (_) async {
          if (!releaseEntered.isCompleted) {
            releaseEntered.complete();
          }
          await releaseGate.future;
        };

        await tester.tap(find.text('删除选中 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('确认删除'), findsOneWidget);
        await tester.tap(find.text('删除'));
        await tester.pump();
        for (var i = 0; i < 40 && !releaseEntered.isCompleted; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        expect(releaseEntered.isCompleted, isTrue);

        late Future<void> exitFuture;
        await tester.runAsync(() async {
          exitFuture = windowService.forceExitApp();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
        expect(closeDbCalls, 0);

        await tester.runAsync(() => isar.close());
        releaseGate.complete();
        await tester.runAsync(() async {
          await exitFuture;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pump();

        expect(closeDbCalls, 1);
        expect(find.textContaining('删除失败'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R58-05 CloudPackagesScreen、ImportHistoryDetailScreen、ShareScreen 与 ExportSelectScreen 非栈顶守卫及导出关库收口',
      timeout: const Timeout(Duration(seconds: 30)),
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;

        late Directory tempDir;
        late Isar isar;
        late GameMap mirageMap;
        late int historyId;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r58_05_');
          isar = await _openTestIsar(
            tempDir,
            'r58_05_${DateTime.now().microsecondsSinceEpoch}',
          );
          mirageMap = GameMap(name: 'Mirage', backgroundPath: '', iconPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final g = Grenade(
            title: 'R58分享烟',
            type: GrenadeType.smoke,
            team: TeamType.t,
            xRatio: 0.4,
            yRatio: 0.4,
            uniqueId: 'r58-05-g',
          );
          final history = ImportHistory(
            fileName: 'r58_history.cs2pkg',
            importedAt: DateTime.now(),
            newCount: 1,
            updatedCount: 0,
            skippedCount: 0,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(mirageMap);
            isar.mapLayers.putSync(layer);
            layer.map.value = mirageMap;
            layer.map.saveSync();
            mirageMap.layers.add(layer);
            mirageMap.layers.saveSync();
            isar.grenades.putSync(g);
            g.layer.value = layer;
            g.layer.saveSync();
            layer.grenades.add(g);
            layer.grenades.saveSync();
            isar.importHistorys.putSync(history);
            history.grenades.add(g);
            history.grenades.saveSync();
          });
          historyId = history.id;
        });

        FilePicker? prevPicker;
        try {
          prevPicker = FilePicker.platform;
        } catch (_) {}
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        final prevUsingCdn = CloudPackageService.isUsingCDN;

        addTearDown(() async {
          tester.view.reset();
          CloudPackageService.switchSource(prevUsingCdn);
          FilePicker.platform = prevPicker ?? FilePickerWindows();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        // 1) CloudPackagesScreen 非栈顶拦截 _downloadAndImport 与下载源切换 onSelected
        final gate = Completer<void>();
        final cloudHttpClient = _MockLongTagCloudHttpClient(gate);
        var downloadRequestCount = 0;
        final countingClient = _CountingCloudHttpClient(
          cloudHttpClient,
          onRequest: (url) {
            if (url.toString().endsWith('.cs2pkg')) {
              downloadRequestCount++;
            }
          },
        );
        await HttpOverrides.runZoned(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: const MaterialApp(
                key: ValueKey('r58_05_cloud'),
                home: CloudPackagesScreen(),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 30; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.text('LongTagPkg').evaluate().isNotEmpty) break;
          }
          expect(find.text('LongTagPkg'), findsOneWidget);

          final cloudCtx = tester.element(find.byType(CloudPackagesScreen));
          unawaited(
            Navigator.of(cloudCtx).push<void>(
              MaterialPageRoute(
                builder: (_) => const Scaffold(body: Text('R58CloudSub')),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final downloadBtn = tester.widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '下载',
              skipOffstage: false,
            ),
          );
          final sourceMenuBtn = tester.widget<PopupMenuButton<bool>>(
            find.byType(PopupMenuButton<bool>, skipOffstage: false),
          );
          downloadBtn.onPressed?.call();
          sourceMenuBtn.onSelected?.call(!prevUsingCdn);
          await tester.pump();
          expect(downloadRequestCount, 0);
          expect(CloudPackageService.isUsingCDN, prevUsingCdn);
        }, createHttpClient: (_) => countingClient);

        // 2) ImportHistoryDetailScreen 非栈顶拦截详情跳转
        final historyObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              key: const ValueKey('r58_05_history'),
              navigatorObservers: [historyObserver],
              home: ImportHistoryDetailScreen(historyId: historyId),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('R58分享烟').evaluate().isNotEmpty) break;
        }
        expect(find.text('R58分享烟'), findsOneWidget);

        final histCtx = tester.element(find.byType(ImportHistoryDetailScreen));
        unawaited(
          Navigator.of(histCtx).push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('R58HistSub')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final pushedBeforeHist = historyObserver.pushedCount;
        final tile = tester.widget<ListTile>(
          find.byType(ListTile, skipOffstage: false).first,
        );
        tile.onTap?.call();
        await tester.pump();
        expect(historyObserver.pushedCount, pushedBeforeHist);
        expect(find.byType(GrenadeDetailScreen), findsNothing);

        // 3) ShareScreen 非栈顶拦截进入导出页按钮
        final shareObserver = _CountingNavigatorObserver();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              key: const ValueKey('r58_05_share'),
              navigatorObservers: [shareObserver],
              home: const ShareScreen(),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('选择要分享的道具').evaluate().isNotEmpty) break;
        }
        expect(find.text('选择要分享的道具'), findsOneWidget);

        final shareCtx = tester.element(find.byType(ShareScreen));
        unawaited(
          Navigator.of(shareCtx).push<void>(
            MaterialPageRoute(
              builder: (_) => const Scaffold(body: Text('R58ShareSub')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final pushedBeforeShare = shareObserver.pushedCount;
        final shareBtn = tester.widget<ElevatedButton>(
          find.ancestor(
            of: find.text('选择要分享的道具', skipOffstage: false),
            matching: find.byWidgetPredicate(
              (w) => w is ElevatedButton,
              skipOffstage: false,
            ),
          ),
        );
        shareBtn.onPressed?.call();
        await tester.pump();
        expect(shareObserver.pushedCount, pushedBeforeShare);
        expect(find.byType(ExportSelectScreen), findsNothing);

        // 4) ExportSelectScreen _doExport 查库期间关库抛 IsarError 时静默收敛不弹错误 SnackBar
        final closeOnExportIsar = _R58CloseOnGrenadeGetIsar(isar);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(closeOnExportIsar)],
            child: MaterialApp(
              key: const ValueKey('r58_05_export'),
              home: ExportSelectScreen(mode: 2, singleMap: mirageMap),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (find.text('分享 (1 个道具)').evaluate().isNotEmpty &&
              find.textContaining('预计导出包体').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.text('分享 (1 个道具)'), findsOneWidget);

        await tester.tap(find.text('分享 (1 个道具)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump();

        expect(isar.isOpen, isFalse);
        expect(find.textContaining('导出失败'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R60 底部导航栏与设置分区窄视口高倍缩放回归', () {
    testWidgets(
      'R60-04: LiquidGlassNavigationBar 在 320px 窄屏与 3.0x 缩放下保持 70px 高度且不溢出可点击',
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

        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        var selected = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              bottomNavigationBar: StatefulBuilder(
                builder: (_, setState) => LiquidGlassNavigationBar(
                  selectedIndex: selected,
                  onDestinationSelected: (idx) =>
                      setState(() => selected = idx),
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
        final navItemFinder = find.ancestor(
          of: find.text('地图库'),
          matching: find.byType(InkWell),
        );
        expect(
          tester.getSize(navItemFinder).height,
          closeTo(AppBreakpoints.mobileBottomBarHeight, 0.5),
        );
        expect(find.text('地图库'), findsOneWidget);
        expect(find.text('传输'), findsOneWidget);
        expect(find.text('设置'), findsOneWidget);

        await tester.tap(find.text('设置'));
        await tester.pumpAndSettle();
        expect(selected, 2);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R60-05: SettingsSections 在 800px 桌面最小窗口高倍缩放切上下布局，1280px @ 1.0x 保持 trailing 契约',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final prevIsDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = true;
        addTearDown(
            () => SettingsService.debugIsDesktopOverride = prevIsDesktop);

        late Directory tempDir;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r60_05_settings_');
        });
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pathChannel,
          (call) async => tempDir.path,
        );
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        // 1) 1280x900 @ 1.0x：保持 themeTile.trailing 为 SegmentedButton<int>
        tester.view.physicalSize = const Size(1280, 900);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final wideThemeTile = tester.widget<ListTile>(
          find.ancestor(
            of: find.text('主题模式'),
            matching: find.byType(ListTile),
          ),
        );
        expect(wideThemeTile.trailing, isA<SegmentedButton<int>>());

        // 2) 800px 桌面最小宽度 + 2.5x 缩放：卡片约 446px 自动切为上下布局，数据管理与快捷键无溢出
        tester.view.physicalSize = const Size(800, 1200);
        tester.platformDispatcher.textScaleFactorTestValue = 2.5;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final scaledTitlePos = tester.getBottomLeft(find.text('主题模式'));
        final scaledSegPos = tester.getTopLeft(
          find.descendant(
            of: find.byType(GeneralAppearanceSection),
            matching: find.byType(SegmentedButton<int>),
          ),
        );
        expect(scaledSegPos.dy, greaterThan(scaledTitlePos.dy));

        await tester.tap(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 3) 独立校验 DesktopHotkeySection 在超长组合键与窄宽双分支下 keyBadge 均不溢出
        final longHotkeys = <HotkeyAction, HotkeyConfig>{
          HotkeyAction.toggleOverlay: HotkeyConfig(
            key: LogicalKeyboardKey.numpadEnter,
            modifiers: {
              LogicalKeyboardKey.control,
              LogicalKeyboardKey.alt,
              LogicalKeyboardKey.shift,
            },
          ),
        };
        tester.view.physicalSize = const Size(320, 640);
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: DesktopHotkeySection(
                  hotkeys: longHotkeys,
                  onEditHotkey: (_, __) {},
                  onResetHotkeys: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        tester.view.physicalSize = const Size(800, 600);
        tester.platformDispatcher.textScaleFactorTestValue = 1.0;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final keyText = tester.widget<Text>(
          find.text(longHotkeys[HotkeyAction.toggleOverlay]!.toDisplayString()),
        );
        expect(keyText.maxLines, 1);
        expect(keyText.overflow, TextOverflow.ellipsis);
      },
    );
  });

  group('R62 数据管理弹窗窄屏高倍缩放回归', () {
    testWidgets(
      'R62-03: SettingsDataActions 清空地图道具与删除自定义地图弹窗在 320x640 @ 3.0x 下无溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r62_03_data_dialogs_');
          isar = await _openTestIsar(tempDir, 'r62_03_data_dialogs');
          final map = GameMap(name: 'R62CustomMap', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          final grenade = Grenade(
            title: 'R62测试道具',
            type: GrenadeType.smoke,
            xRatio: 0.4,
            yRatio: 0.4,
          );
          isar.writeTxnSync(() {
            isar.gameMaps.putSync(map);
            isar.mapLayers.putSync(layer);
            layer.map.value = map;
            layer.map.saveSync();
            map.layers.add(layer);
            map.layers.saveSync();
            isar.grenades.putSync(grenade);
            grenade.layer.value = layer;
            grenade.layer.saveSync();
            layer.grenades.add(grenade);
            layer.grenades.saveSync();
          });
        });

        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (isar.isOpen) await isar.close(deleteFromDisk: true);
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
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              theme: AppTheme.dark(),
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
        await tester.pumpAndSettle();

        Future<void> waitDialogAppeared() async {
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 20));
            if (find.byType(AlertDialog).evaluate().isNotEmpty) break;
          }
          await tester.pumpAndSettle();
        }

        unawaited(
          SettingsDataActions.showDeleteMapGrenadesDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitDialogAppeared();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('清空地图道具'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);

        unawaited(
          SettingsDataActions.showDeleteCustomMapsDialog(
            context: hostCtx,
            ref: hostRef,
          ),
        );
        await waitDialogAppeared();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('删除自定义地图'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('取消'));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R63 数据传输窄屏高倍缩放 UI 溢出回归', () {
    testWidgets(
      'R63-04 DataTransferHubScreen 在 1.0x 精确保持 180 卡片高度且极窄高倍缩放不垂直溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.0),
                ),
                child: child!,
              ),
              home: const DataTransferHubScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final cardRectAt1x = tester.getRect(find.byType(Card).first);
        expect(cardRectAt1x.height, closeTo(180.0, 0.5));
        expect(tester.takeException(), isNull);

        for (final size in const [Size(240, 560), Size(720, 600)]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2.2),
                  ),
                  child: child!,
                ),
                home: const DataTransferHubScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('导入道具包'), findsOneWidget);
          await tester.scrollUntilVisible(
            find.text('导出与分享'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text('导出与分享'), findsOneWidget);
          await tester.scrollUntilVisible(
            find.text('局域网同步'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          expect(find.text('局域网同步'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'R63-05 ExportBottomActionBar 估算提示与 LanSyncReceiveSection 待处理卡片在极窄高倍缩放不横向溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        late Directory tempDir;
        late Isar isar;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r63_ui_');
          isar = await _openTestIsar(
            tempDir,
            'r63_ui_${DateTime.now().microsecondsSinceEpoch}',
          );
        });
        addTearDown(() async {
          tester.view.reset();
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        tester.view.physicalSize = const Size(220, 400);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2.0),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ExportBottomActionBar(
                  enabled: true,
                  selectedCount: 5,
                  isExporting: false,
                  isEstimating: true,
                  exportEstimate: null,
                  estimateError: null,
                  onExport: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.ancestor(
            of: find.text('正在估算导出包体...'),
            matching: find.byType(Expanded),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        var rejectedId = '';
        var approvedId = '';
        var removedId = '';
        var importedId = '';
        final controller = _FakeR63ReceiveController(
          isar: isar,
          incoming: [
            LanIncomingTransferRequest(
              id: 'req-1',
              fileName: 'very_long_mirage_sync_package_name_2026.cs2pkg',
              sizeBytes: 2048,
              requestedAt: DateTime(2026, 12, 1),
              status: LanIncomingTransferRequestStatus.pending,
              senderName: 'SenderDeviceLongName',
              scopeSummary: '全部地图',
            ),
          ],
          tasks: [
            LanReceivedPackageTask(
              id: 'task-1',
              filePath: p.join(tempDir.path, 'pending.cs2pkg'),
              fileName: 'very_long_pending_received_package_2026.cs2pkg',
              sizeBytes: 4096,
              receivedAt: DateTime(2026, 12, 1),
              status: LanReceiveTaskStatus.pending,
              remoteAddress: '192.168.1.99',
            ),
          ],
        );
        addTearDown(controller.dispose);

        tester.view.physicalSize = const Size(240, 760);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2.0),
              ),
              child: child!,
            ),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(8),
                child: LanSyncReceiveSection(
                  receiveController: controller,
                  silentImportEnabled: false,
                  onRefreshLocalIps: () {},
                  onToggleReceiveMode: (_) {},
                  onSetSilentImportEnabled: (_) {},
                  onRejectIncomingRequest: (id) => rejectedId = id,
                  onApproveIncomingRequest: (id) => approvedId = id,
                  onRemovePendingTask: (id) => removedId = id,
                  onImportPendingTask: (task) => importedId = task.id,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final rejectWrapFinder = find.ancestor(
          of: find.text('拒绝'),
          matching: find.byType(Wrap),
        );
        expect(rejectWrapFinder, findsOneWidget);
        final rejectWrap = tester.widget<Wrap>(rejectWrapFinder);
        expect(rejectWrap.alignment, WrapAlignment.end);
        expect(rejectWrap.spacing, 8);
        expect(rejectWrap.runSpacing, 6);

        final importWrapFinder = find.ancestor(
          of: find.text('立即导入'),
          matching: find.byType(Wrap),
        );
        expect(importWrapFinder, findsOneWidget);
        final importWrap = tester.widget<Wrap>(importWrapFinder);
        expect(importWrap.alignment, WrapAlignment.end);
        expect(importWrap.spacing, 8);
        expect(importWrap.runSpacing, 6);

        await tester.ensureVisible(find.text('拒绝'));
        await tester.tap(find.text('拒绝'));
        await tester.ensureVisible(find.text('同意'));
        await tester.tap(find.text('同意'));
        await tester.ensureVisible(find.text('移除'));
        await tester.tap(find.text('移除'));
        await tester.ensureVisible(find.text('立即导入'));
        await tester.tap(find.text('立即导入'));
        expect(rejectedId, 'req-1');
        expect(approvedId, 'req-1');
        expect(removedId, 'task-1');
        expect(importedId, 'task-1');
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('R64 桌面设置侧边栏高倍缩放溢出回归', () {
    testWidgets(
      'R64-01: SettingsScreen 桌面侧边栏在 800x600 @ 3.0x 下零溢出且可滚动切换分类，1280x900 @ 1.0x 保持页脚撑底',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final prevIsDesktop = SettingsService.debugIsDesktopOverride;
        SettingsService.debugIsDesktopOverride = true;
        addTearDown(
          () => SettingsService.debugIsDesktopOverride = prevIsDesktop,
        );

        late Directory tempDir;
        await tester.runAsync(() async {
          tempDir =
              await Directory.systemTemp.createTemp('gh_r64_01_settings_');
        });
        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          pathChannel,
          (call) async => tempDir.path,
        );
        final settings = SettingsService();
        await tester.runAsync(() => settings.init());
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            if (await tempDir.exists()) {
              await tempDir.delete(recursive: true);
            }
          });
        });

        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        tester.view.physicalSize = const Size(1280, 900);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: AppTheme.dark(),
              home:
                  SettingsScreen(settingsService: settings, isActiveTab: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final sidebarFinder = find.ancestor(
          of: find.text('设置分类'),
          matching: find.byType(Container),
        );
        final sidebarRect1x = tester.getRect(sidebarFinder.first);
        expect(sidebarRect1x.width, closeTo(224.0, 0.5));
        final footerRect1x = tester.getRect(find.text('Grenade Helper'));
        expect(footerRect1x.bottom, greaterThan(sidebarRect1x.bottom - 36.0));

        tester.view.physicalSize = const Size(800, 600);
        tester.platformDispatcher.textScaleFactorTestValue = 3.0;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('快捷键与悬浮窗'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: find.byType(AnimatedSwitcher),
            matching: find.text('快捷键与悬浮窗'),
          ),
          findsOneWidget,
        );
        expect(find.byType(DesktopHotkeySection), findsOneWidget);

        await tester.ensureVisible(find.text('数据管理'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('数据管理'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: find.byType(AnimatedSwitcher),
            matching: find.text('数据管理'),
          ),
          findsOneWidget,
        );
        expect(find.byType(DesktopDataStorageSection), findsOneWidget);

        await tester.ensureVisible(find.text('Grenade Helper'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('外观与地图'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('外观与地图'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(
            of: find.byType(AnimatedSwitcher),
            matching: find.text('外观与地图'),
          ),
          findsOneWidget,
        );
        expect(find.byType(GeneralAppearanceSection), findsOneWidget);
      },
    );
  });

  group('Goal R1 视频底栏窄屏高倍字号布局回归', () {
    testWidgets(
        'R1-2: DesktopVideoBottomBar 在 300x72 且 TextScaler=2.5 下无溢出并缩放时间文本',
        (tester) async {
      final capturedErrors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        capturedErrors.add(details);
        prevOnError?.call(details);
      };
      addTearDown(() => FlutterError.onError = prevOnError);

      final videoController = _FakeVideoPlayerController();
      await videoController.initialize();
      await videoController.seekTo(const Duration(seconds: 10));
      final chewieController = ChewieController(
        videoPlayerController: videoController,
        autoInitialize: false,
        autoPlay: false,
        showControlsOnInitialize: true,
        customControls: const InstantHideDesktopVideoControls(),
      );
      addTearDown(() async {
        chewieController.dispose();
        await videoController.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2.5),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                height: 72,
                child: DesktopVideoBottomBar(
                  controller: videoController,
                  chewieController: chewieController,
                  hideStuff: false,
                  latestValue: videoController.value,
                  barHeight: 48,
                  subtitleOn: false,
                  onPlayPause: () {},
                  onToggleMute: () {},
                  onToggleSubtitle: () {},
                  onOpenOptions: () {},
                  onExpandCollapse: () {},
                  onDragStart: () {},
                  onDragUpdate: () {},
                  onDragEnd: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final barRect = tester.getRect(find.byType(DesktopVideoBottomBar));
      final labelText = find.textContaining('00:10');
      expect(labelText, findsOneWidget);
      final fittedAncestor = find.ancestor(
        of: labelText,
        matching: find.byWidgetPredicate(
          (w) => w is FittedBox && w.fit == BoxFit.scaleDown,
        ),
      );
      expect(fittedAncestor, findsOneWidget);
      final fittedRect = tester.getRect(fittedAncestor);
      expect(fittedRect.top, greaterThanOrEqualTo(barRect.top - 0.5));
      expect(fittedRect.bottom, lessThanOrEqualTo(barRect.bottom + 0.5));
      expect(capturedErrors, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Goal R2 弹窗自毁、关库保护与高倍字号布局零溢出回归', () {
    testWidgets('R2-7: showFavoriteFolderPickerDialog 新建夹后宿主中止且被遮挡时安全自毁不残留',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      late int mapId;

      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_r2_picker_dismiss_');
        realIsar = await _openTestIsar(
          tempDir,
          'r2_picker_dismiss_${DateTime.now().microsecondsSinceEpoch}',
        );
        final map = GameMap(name: 'Mirage', backgroundPath: '');
        await realIsar.writeTxn(() => realIsar.gameMaps.put(map));
        mapId = map.id;
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      final folderService = FavoriteFolderService(realIsar);
      var aborted = false;
      int? pickedResult = -1;
      late BuildContext hostCtx;

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      await tester.pump();

      late final Future<int?> pickerFuture;
      await tester.runAsync(() async {
        pickerFuture = detail_dialogs
            .showFavoriteFolderPickerDialog(
              hostCtx,
              folderService: folderService,
              mapId: mapId,
              isCancelled: () => aborted,
            )
            .then((v) => pickedResult = v);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(find.text('选择收藏夹'), findsOneWidget);

      await tester.tap(find.text('新建收藏夹'));
      await tester.pumpAndSettle();
      expect(find.text('输入收藏夹名称'), findsOneWidget);

      // 模拟宿主页面已中止，且上层弹出新弹窗遮挡收藏夹选择框
      aborted = true;
      await tester.enterText(find.byType(TextField), 'R2自毁测试夹');
      unawaited(
        showDialog<void>(
          context: hostCtx,
          builder: (_) => const AlertDialog(content: Text('遮挡上层弹窗')),
        ),
      );
      await tester.pumpAndSettle();

      // 关闭遮挡层再触发“新建收藏夹”完成，期间再次推入新弹窗确保 dismissSelf 移除自身不误关上层
      Navigator.of(hostCtx).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建'));
      await tester.pump();
      unawaited(
        showDialog<void>(
          context: hostCtx,
          builder: (_) => const AlertDialog(content: Text('上层守护弹窗')),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => pickerFuture);

      expect(pickedResult, isNull);
      expect(find.text('选择收藏夹'), findsNothing);
      expect(find.text('上层守护弹窗'), findsOneWidget);
      Navigator.of(hostCtx).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('R2-8: SettingsDataActions 清空道具与删自定义地图在 Isar 已关闭态调用不抛异常',
        (tester) async {
      late Directory tempDir;
      late Isar realIsar;
      await tester.runAsync(() async {
        tempDir =
            await Directory.systemTemp.createTemp('gh_r2_settings_closed_');
        realIsar = await _openTestIsar(
          tempDir,
          'r2_settings_closed_${DateTime.now().microsecondsSinceEpoch}',
        );
        await realIsar.close();
      });
      addTearDown(() async {
        await tester.runAsync(() => _closeAndDeleteDir(tempDir, realIsar));
      });

      late BuildContext hostCtx;
      late WidgetRef hostRef;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [isarProvider.overrideWithValue(realIsar)],
          child: MaterialApp(
            theme: AppTheme.dark(),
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
      await tester.pump();

      await SettingsDataActions.showDeleteMapGrenadesDialog(
        context: hostCtx,
        ref: hostRef,
      );
      await SettingsDataActions.showDeleteCustomMapsDialog(
        context: hostCtx,
        ref: hostRef,
      );
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('R2-10~13: 3.0x 高倍字号在悬浮窗、弹窗、视频 LIVE 与首页卡片下零 RenderFlex 溢出',
        (tester) async {
      final capturedErrors = <FlutterErrorDetails>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        capturedErrors.add(details);
        prevOnError?.call(details);
      };
      addTearDown(() => FlutterError.onError = prevOnError);

      final hotkeys = {
        HotkeyAction.prevGrenade: HotkeyConfig(key: LogicalKeyboardKey.pageUp),
        HotkeyAction.nextGrenade:
            HotkeyConfig(key: LogicalKeyboardKey.pageDown),
        HotkeyAction.prevStep: HotkeyConfig(key: LogicalKeyboardKey.arrowLeft),
        HotkeyAction.nextStep: HotkeyConfig(key: LogicalKeyboardKey.arrowRight),
        HotkeyAction.toggleSmoke: HotkeyConfig(key: LogicalKeyboardKey.digit1),
        HotkeyAction.toggleFlash: HotkeyConfig(key: LogicalKeyboardKey.digit2),
        HotkeyAction.toggleMolotov:
            HotkeyConfig(key: LogicalKeyboardKey.digit3),
        HotkeyAction.toggleHE: HotkeyConfig(key: LogicalKeyboardKey.digit4),
        HotkeyAction.toggleWallbang:
            HotkeyConfig(key: LogicalKeyboardKey.digit5),
        HotkeyAction.increaseNavSpeed:
            HotkeyConfig(key: LogicalKeyboardKey.equal),
        HotkeyAction.decreaseNavSpeed:
            HotkeyConfig(key: LogicalKeyboardKey.minus),
      };
      const grenade = OverlayGrenadeItem(
        id: 1,
        title: '长名称超视口道具测试',
        type: GrenadeType.smoke,
        xRatio: 0.5,
        yRatio: 0.5,
        steps: [
          OverlayStepItem(
            stepIndex: 0,
            title: '步骤一',
            description: '说明',
            medias: [],
          ),
        ],
      );

      // 1) 悬浮窗 300x400 @ 3.0x 标题栏/底栏/提示页
      tester.view.physicalSize = const Size(300, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(3.0),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: Column(
              children: [
                OverlayTitleBar(
                  mapName: 'Mirage',
                  grenadeTitle: 'A包点跳投烟',
                  navSpeedLevel: 3,
                  hotkeys: hotkeys,
                  activeFilters: const {0, 1},
                  onStartDrag: () {},
                  onToggleFilter: (_) {},
                  onClose: () {},
                ),
                const Expanded(child: OverlayEmptyPrompt.noMap()),
                OverlayFooter(
                  hasMap: true,
                  currentGrenade: grenade,
                  clusterIndex: 0,
                  clusterTotal: 3,
                  currentStepIndex: 0,
                  hotkeys: hotkeys,
                  onPrevGrenade: () {},
                  onNextGrenade: () {},
                  onPrevStep: () {},
                  onNextStep: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(capturedErrors, isEmpty);

      // 2) 移动端 320x568 @ 3.0x 弹窗 scrollable 与首页非现役地图卡片
      tester.view.physicalSize = const Size(320, 568);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(3.0),
            ),
            child: child!,
          ),
          home: Scaffold(
            body: SizedBox(
              width: 288,
              height: 220 + (3.0 - 1.0) * 48,
              child: ReservePoolFolderCard(
                maps: [
                  GameMap(name: 'Mirage', backgroundPath: ''),
                  GameMap(name: 'Office', backgroundPath: ''),
                ],
                index: 0,
                totalGrenadeCount: 12,
                onTap: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final dialogCtx = tester.element(find.byType(ReservePoolFolderCard));
      unawaited(
        showImportConflictNoticeDialog(
          dialogCtx,
          const ImportConflictNotice(
            newerLocalGrenades: [],
            newerLocalDeleteConflicts: [],
            newerLocalFavoriteFolderDeletes: ['Mirage/自定义夹', 'Inferno/默认夹'],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('发现同步冲突'), findsOneWidget);
      expect(
        tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
        isTrue,
      );
      expect(capturedErrors, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Goal R4 窄视口与 3.0x 字号弹窗菜单抗溢出回归', () {
    testWidgets(
      'R4-10, R4-12 & R4-14b: 3.0x 大字号窄视口下 CloudPackagesScreen 排序菜单、LanSync 帮助弹框及 AreaManagerScreen 标题无溢出',
      (tester) async {
        final capturedErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          capturedErrors.add(details);
        };
        try {
          // 1) showLanSendModeHelpDialog (R4-12)：scrollable: true 且仅单一 SingleChildScrollView，窄屏 3.0x 无溢出
          await tester.pumpWidget(
            MaterialApp(
              theme: AppTheme.dark(),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  size: const Size(320, 400),
                  textScaler: const TextScaler.linear(3.0),
                ),
                child: child!,
              ),
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => TextButton(
                    onPressed: () => showLanSendModeHelpDialog(ctx),
                    child: const Text('打开帮助'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开帮助'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('同步模式说明'), findsOneWidget);
          expect(
            tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
            isTrue,
          );
          expect(find.byType(SingleChildScrollView), findsOneWidget);
          expect(capturedErrors, isEmpty);
          await tester.tap(find.text('我知道了'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          // 2) AreaManagerScreen (R4-14b)：窄屏 3.0x 下区域分区标题 Flexible 折行不溢出
          SharedPreferences.setMockInitialValues({});
          late Directory dir;
          late Isar isar;
          late GameMap map;
          late Tag customTag;
          await tester.runAsync(() async {
            dir = await Directory.systemTemp.createTemp('gh_r4_14b_area_');
            isar = await _openTestIsar(
              dir,
              'r4_14b_${DateTime.now().microsecondsSinceEpoch}',
            );
            await isar.writeTxn(() async {
              map = GameMap(name: 'Mirage', backgroundPath: '');
              await isar.gameMaps.put(map);
              customTag = Tag(
                tagUuid: 'r4-14b-tag',
                name: '超长自定义区域名测试不溢出',
                colorValue: 0xFF4CAF50,
                dimension: TagDimension.area,
                mapId: map.id,
              );
              await isar.tags.put(customTag);
              await isar.mapAreas.put(
                MapArea(
                  name: '超长自定义区域名测试不溢出',
                  colorValue: 0xFF4CAF50,
                  strokes: '[[[0.1,0.1],[0.2,0.2]]]',
                  mapId: map.id,
                  tagId: customTag.id,
                  createdAt: DateTime.now(),
                ),
              );
            });
          });
          addTearDown(() async {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await tester.runAsync(() => _closeAndDeleteDir(dir, isar));
          });

          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    size: const Size(300, 520),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: AreaManagerScreen(gameMap: map),
              ),
            ),
          );
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('自定义区域').evaluate().isNotEmpty) break;
          }
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('自定义区域'), findsOneWidget);
          expect(capturedErrors, isEmpty);

          // 3) CloudPackagesScreen (R4-10)：打开排序 PopupMenu 在 3.0x 大字号窄屏下不产生水平溢出
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                theme: AppTheme.dark(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    size: const Size(300, 520),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: const CloudPackagesScreen(),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.byIcon(Icons.cloud_outlined));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('CDN 加速 (国内推荐)'), findsOneWidget);
          expect(capturedErrors, isEmpty);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );
  });

  group('Goal R5 导入预览空态与极端视口高倍字号布局回归', () {
    testWidgets(
      'R5-8: ImportPreviewScreen 有道具且有元数据变更但类型筛选结果为空时展示无匹配提示而非空白',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar isar;
        late String pkgPath;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r5_8_preview_');
          isar = await _openTestIsar(
            tempDir,
            'r5_8_preview_${DateTime.now().microsecondsSinceEpoch}',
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
          });

          pkgPath = p.join(tempDir.path, 'r5_8.cs2pkg');
          final stageDir = Directory(p.join(tempDir.path, 'stage'))
            ..createSync();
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
                    'tagUuid': 'r5-8-tag-uuid',
                    'mapName': 'Mirage',
                    'name': 'R5筛选标签',
                    'colorValue': 0xFF4CAF50,
                    'dimension': TagDimension.custom,
                    'isSystem': false,
                    'sortOrder': 0,
                    'updatedAt': DateTime.now().millisecondsSinceEpoch,
                  },
                ],
                'grenades': [
                  {
                    'uniqueId': 'r5-8-smoke-1',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': 'R5预览烟雾弹',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
                    'x': 0.5,
                    'y': 0.5,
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
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: ImportPreviewScreen(filePath: pkgPath),
            ),
          ),
        );

        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('R5预览烟雾弹').evaluate().isNotEmpty) break;
        }
        expect(find.text('R5预览烟雾弹'), findsOneWidget);

        // 切换到没有道具的闪光弹筛选：必须展示「无匹配的道具」而不是空白页
        await tester.ensureVisible(find.text('闪光'));
        await tester.tap(find.text('闪光'), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.text('无匹配的道具'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'R5-9: 弹窗与紧凑空态标签抽屉不再双重嵌套垂直 SingleChildScrollView',
      (tester) async {
        tester.view.physicalSize = const Size(480, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r5_9_scroll_');
          isar = await _openTestIsar(
            tempDir,
            'r5_9_scroll_${DateTime.now().microsecondsSinceEpoch}',
          );
          final orphanFile = File(p.join(tempDir.path, 'orphan_r5_9.jpg'))
            ..writeAsBytesSync([1, 2, 3]);
          expect(orphanFile.existsSync(), isTrue);
          map = GameMap(name: 'CustomR5TestMap', backgroundPath: '');
          layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(map);
            await isar.mapLayers.put(layer);
            layer.map.value = map;
            await layer.map.save();
            map.layers.add(layer);
            await map.layers.save();
          });
          final tagSvc = TagService(isar);
          await tagSvc.initializeSystemTags(map.id, map.name);
          final seededTags =
              isar.tags.filter().mapIdEqualTo(map.id).findAllSync();
          for (final t in seededTags) {
            if (t.dimension != TagDimension.role) {
              await tagSvc.deleteTag(t.id, deleteRelatedAreas: true);
            }
          }
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        void expectNoNestedVerticalSingleScroll() {
          for (final elem in find.byType(SingleChildScrollView).evaluate()) {
            final nested = find.descendant(
              of: find.byWidget(elem.widget),
              matching: find.byType(SingleChildScrollView),
            );
            expect(nested.evaluate().length, 0);
          }
        }

        // 1) 局域网接收确认弹窗与手动 IP 输入弹窗
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Column(
                  children: [
                    ElevatedButton(
                      onPressed: () => showDialog<bool>(
                        context: ctx,
                        builder: (dCtx) =>
                            buildLanIncomingTransferApprovalDialog(
                          dCtx,
                          LanIncomingTransferRequest(
                            id: 'r5-9-req',
                            fileName: 'sync.cs2pkg',
                            sizeBytes: 1024,
                            requestedAt: DateTime(2026, 12, 1),
                            status: LanIncomingTransferRequestStatus.pending,
                          ),
                        ),
                      ),
                      child: const Text('打开接收弹窗'),
                    ),
                    ElevatedButton(
                      onPressed: () => showLanManualSendDialog(
                        ctx,
                        initialHost: '192.168.1.2',
                        initialPort: '19090',
                      ),
                      child: const Text('打开手动弹窗'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开接收弹窗'));
        await tester.pumpAndSettle();
        expect(find.text('收到传输请求'), findsOneWidget);
        expectNoNestedVerticalSingleScroll();
        await tester.tap(find.text('拒绝'));
        await _waitDialogDismissed(tester);

        await tester.tap(find.text('打开手动弹窗'));
        await tester.pumpAndSettle();
        expect(find.text('手动输入IP地址和端口'), findsOneWidget);
        expectNoNestedVerticalSingleScroll();
        await tester.tap(find.text('取消'));
        await _waitDialogDismissed(tester);

        // 2) 设置页孤儿媒体扫描清理弹窗 + 地图紧凑空态标签页
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: Column(
                    children: [
                      ElevatedButton(
                        onPressed: () =>
                            SettingsDataActions.scanAndCleanupOrphanMediaFiles(
                          context: ctx,
                          ref: ref,
                        ),
                        child: const Text('打开孤儿清理弹窗'),
                      ),
                      ElevatedButton(
                        onPressed: () => map_sheets.showTagFilterSheet(
                          hostContext: ctx,
                          ref: ref,
                          gameMap: map,
                          layerId: layer.id,
                        ),
                        child: const Text('打开标签抽屉'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开孤儿清理弹窗'));
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('发现孤儿媒体文件').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 260));
        expect(find.text('发现孤儿媒体文件'), findsOneWidget);
        expectNoNestedVerticalSingleScroll();
        await tester.tap(find.text('取消'));
        await _waitDialogDismissed(tester);

        // 缩小窗口进入紧凑态，独立渲染单按钮入口防止在 360x260 下被上方控件顶出视口
        tester.view.physicalSize = const Size(360, 260);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [isarProvider.overrideWithValue(isar)],
            child: MaterialApp(
              home: Consumer(
                builder: (ctx, ref, _) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () => map_sheets.showTagFilterSheet(
                      hostContext: ctx,
                      ref: ref,
                      gameMap: map,
                      layerId: layer.id,
                    ),
                    child: const Text('打开标签抽屉'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('打开标签抽屉'));
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('暂无标签，点击右上角管理').evaluate().isNotEmpty) break;
        }
        await tester.pump(const Duration(milliseconds: 260));
        expect(find.text('暂无标签，点击右上角管理'), findsOneWidget);
        expectNoNestedVerticalSingleScroll();
      },
    );

    testWidgets(
      'R5-10 & R5-11 & R5-12: 320x568 与 3.0x 字号下导出栏、导入预览及媒体占位框零溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        late Directory tempDir;
        late Isar isar;
        late String legacyPkgPath;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r5_10_12_ui_');
          isar = await _openTestIsar(
            tempDir,
            'r5_10_12_ui_${DateTime.now().microsecondsSinceEpoch}',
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
          });
          legacyPkgPath = p.join(tempDir.path, 'legacy_r5_11.cs2pkg');
          final legacyJsonBytes = utf8.encode(
            jsonEncode({
              'schemaVersion': 2,
              'maps': [
                {'mapName': 'Mirage', 'backgroundPath': '', 'iconPath': ''},
                {'mapName': 'Inferno', 'backgroundPath': '', 'iconPath': ''},
              ],
              'grenades': [
                {
                  'uniqueId': 'r5-11-g1',
                  'mapName': 'Mirage',
                  'layerName': 'Default',
                  'title': 'R5旧包道具',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'x': 0.5,
                  'y': 0.5,
                  'steps': const [],
                },
                {
                  'uniqueId': 'r5-11-g2',
                  'mapName': 'Inferno',
                  'layerName': 'Default',
                  'title': 'R5旧包道具2',
                  'type': GrenadeType.smoke,
                  'team': TeamType.t,
                  'x': 0.4,
                  'y': 0.4,
                  'steps': const [],
                },
              ],
            }),
          );
          final legacyArchive = Archive()
            ..addFile(
              ArchiveFile('data.json', legacyJsonBytes.length, legacyJsonBytes),
            );
          await File(legacyPkgPath).writeAsBytes(
            ZipEncoder().encode(legacyArchive),
            flush: true,
          );
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          Widget wrapExtreme(Widget child) => MediaQuery(
                data: const MediaQueryData(
                  size: Size(320, 568),
                  textScaler: TextScaler.linear(3.0),
                ),
                child: child,
              );

          // 1) R5-10 ExportBottomActionBar 在 320x568 @ 3.0x 不溢出
          await tester.pumpWidget(
            MaterialApp(
              builder: (ctx, child) => wrapExtreme(child!),
              home: Scaffold(
                body: const Center(child: Text('内容区')),
                bottomNavigationBar: ExportBottomActionBar(
                  enabled: true,
                  selectedCount: 12,
                  isExporting: false,
                  isEstimating: false,
                  exportEstimate: const ExportPackageEstimate(
                    grenadeCount: 12,
                    mediaFileCount: 3,
                    mediaBytes: 1024 * 1024,
                    dataJsonBytes: 4096,
                    manifestJsonBytes: 512,
                    estimatedPackageBytes: 1024 * 1024 * 2,
                  ),
                  estimateError: null,
                  onExport: () {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // 2) R5-11 ImportPreviewMapSelectionView + ImportPreviewScreen(isLegacyPackage: true) 不溢出
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (ctx, child) => wrapExtreme(child!),
                home: ImportPreviewScreen(filePath: legacyPkgPath),
              ),
            ),
          );
          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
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
          expect(find.byType(LegacyPackageNoticeBanner), findsOneWidget);
          await tester.drag(
            find.byType(Scrollable).first,
            const Offset(0, -320),
          );
          await tester.pumpAndSettle();
          await tester.ensureVisible(find.text('Mirage'));
          await tester.tap(find.text('Mirage'), warnIfMissed: false);
          await tester.pumpAndSettle();
          expect(find.byType(ImportPreviewBottomActionBar), findsOneWidget);

          // 3) R5-12 GrenadePreviewScreen 缺失媒体占位框在 320x568 @ 3.0x 不溢出
          await tester.pumpWidget(
            MaterialApp(
              builder: (ctx, child) => wrapExtreme(child!),
              home: GrenadePreviewScreen(
                grenade: GrenadePreviewItem(
                  uniqueId: 'r5-12-g1',
                  title: 'R5缺失媒体预览道具',
                  type: GrenadeType.smoke,
                  mapName: 'Mirage',
                  layerName: 'Default',
                  author: null,
                  status: ImportStatus.newItem,
                  updatedAt: DateTime(2026, 12, 1),
                  rawData: const {
                    'steps': [
                      {
                        'title': '步骤1',
                        'description': '占位测试',
                        'medias': [
                          {
                            'fileName': 'missing_media_r5_12.jpg',
                            'type': MediaType.image,
                          },
                        ],
                      },
                    ],
                  },
                ),
                memoryImages: const {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('无法加载媒体'), findsOneWidget);

          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R6-5: ImportHistoryDetailScreen 在 320x568 与 3.0x 字号下回读横幅与列表全页可滚不溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        late Directory tempDir;
        late Isar isar;
        late int historyId;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r6_5_hist_');
          isar = await _openTestIsar(
            tempDir,
            'r6_5_hist_${DateTime.now().microsecondsSinceEpoch}',
          );
          final pkgPath = p.join(tempDir.path, 'r6_5_fallback.cs2pkg');
          final stageDir = Directory(p.join(tempDir.path, 'stage'))
            ..createSync();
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
                    'uniqueId': 'r6-5-g1',
                    'mapName': 'Mirage',
                    'layerName': 'Default',
                    'title': 'R6历史详情回读测试道具',
                    'type': GrenadeType.smoke,
                    'team': TeamType.t,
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
          final history = ImportHistory(
            fileName: 'r6_5_fallback.cs2pkg',
            importedAt: DateTime(2026, 12, 3, 9, 0),
            newCount: 1,
            updatedCount: 0,
            skippedCount: 0,
          );
          await isar.writeTxn(() async {
            historyId = await isar.importHistorys.put(history);
          });
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (_) async => tempDir.path);
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: ImportHistoryDetailScreen(historyId: historyId),
              ),
            ),
          );
          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(CustomScrollView).evaluate().isNotEmpty) break;
          }
          expect(find.byType(CustomScrollView), findsOneWidget);
          expect(find.text('历史关联记录缺失，当前列表已从原始同步包回读。'), findsOneWidget);
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -240),
          );
          await tester.pumpAndSettle();
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R6-7: showTagFilterSheet 在 320x568 与 3.0x 字号下自动切换紧凑模式且无溢出',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late GameMap map;
        late MapLayer layer;
        late Tag t1;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r6_7_sheet_');
          isar = await _openTestIsar(
            tempDir,
            'r6_7_sheet_${DateTime.now().microsecondsSinceEpoch}',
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
            t1 = Tag(
              name: '中路一线烟',
              colorValue: 0xFF4CAF50,
              dimension: TagDimension.purpose,
              mapId: map.id,
              tagUuid: 'r6-7-tag-1',
            );
            final t2 = Tag(
              name: '快速配合闪',
              colorValue: 0xFFFF9800,
              dimension: TagDimension.custom,
              mapId: map.id,
              tagUuid: 'r6-7-tag-2',
            );
            await isar.tags.putAll([t1, t2]);
          });
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                isarProvider.overrideWithValue(isar),
                selectedTagIdsProvider.overrideWith((ref) => {t1.id}),
              ],
              child: MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(320, 568),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: Consumer(
                  builder: (ctx, ref, _) => Scaffold(
                    body: ElevatedButton(
                      onPressed: () => map_sheets.showTagFilterSheet(
                        hostContext: ctx,
                        ref: ref,
                        gameMap: map,
                        layerId: layer.id,
                      ),
                      child: const Text('打开标签筛选'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.tap(find.text('打开标签筛选'));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('标签筛选').evaluate().isNotEmpty) break;
          }
          await tester.pumpAndSettle();
          expect(find.text('标签筛选'), findsOneWidget);
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );

    testWidgets(
      'R18-3 ExportSelectScreen 在 900x425 @ 3.0x 选中道具估算体积态下主列表保留充足视口高度且无溢出',
      (tester) async {
        tester.view.physicalSize = const Size(900, 425);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late GameMap mirage;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r18_3_export_');
          isar = await _openTestIsar(
            tempDir,
            'r18_3_${DateTime.now().microsecondsSinceEpoch}',
          );
          mirage = GameMap(name: 'Mirage', backgroundPath: '');
          final layer = MapLayer(name: 'Default', assetPath: '', sortOrder: 0);
          await isar.writeTxn(() async {
            await isar.gameMaps.put(mirage);
            await isar.mapLayers.put(layer);
            layer.map.value = mirage;
            await layer.map.save();
            mirage.layers.add(layer);
            await mirage.layers.save();
            for (var i = 1; i <= 4; i++) {
              final g = Grenade(
                title: 'R18矮屏测试烟雾弹$i',
                type: GrenadeType.smoke,
                team: TeamType.t,
                xRatio: 0.2 * i,
                yRatio: 0.4,
                uniqueId: 'r18-3-g-$i',
              );
              await isar.grenades.put(g);
              g.layer.value = layer;
              await g.layer.save();
              layer.grenades.add(g);
            }
            await layer.grenades.save();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(900, 425),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: ExportSelectScreen(mode: 2, singleMap: mirage),
              ),
            ),
          );

          for (var i = 0; i < 60; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.text('R18矮屏测试烟雾弹1').evaluate().isNotEmpty) break;
          }
          expect(find.text('R18矮屏测试烟雾弹1'), findsOneWidget);

          // 验证默认全选含体积估算态及取消勾选交互后的估算态均维持充足主列表视口
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.textContaining('分享 (4 个道具)').evaluate().isNotEmpty &&
                find.textContaining('预计导出包体').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.textContaining('分享 (4 个道具)'), findsOneWidget);

          final scrollRect = tester.getRect(find.byType(CustomScrollView));
          final bottomBarRect =
              tester.getRect(find.byType(ExportBottomActionBar));
          expect(scrollRect.height, greaterThanOrEqualTo(200.0));
          expect(scrollRect.bottom, lessThanOrEqualTo(bottomBarRect.top + 1.0));

          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -180),
          );
          await tester.pump();
          expect(find.text('R18矮屏测试烟雾弹1'), findsOneWidget);
          await tester.tap(find.text('R18矮屏测试烟雾弹1'));
          for (var i = 0; i < 40; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.textContaining('分享 (3 个道具)').evaluate().isNotEmpty &&
                find.textContaining('预计导出包体').evaluate().isNotEmpty) {
              break;
            }
          }
          expect(find.textContaining('分享 (3 个道具)'), findsOneWidget);

          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -180),
          );
          await tester.pump();
          expect(find.text('R18矮屏测试烟雾弹4'), findsOneWidget);
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'R19-2 ImportPreviewScreen 在 900x425 @ 3.0x 下主列表保留充足视口高度且无溢出',
      (tester) async {
        tester.view.physicalSize = const Size(900, 425);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late String pkgPath;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r19_2_preview_');
          isar = await _openTestIsar(
            tempDir,
            'r19_2_${DateTime.now().microsecondsSinceEpoch}',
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
          });

          pkgPath = p.join(tempDir.path, 'r19_2_preview.cs2pkg');
          await packageFilesInIsolate(
            PackageParams(
              exportDirPath: p.join(tempDir.path, 'stage'),
              zipPath: pkgPath,
              jsonData: jsonEncode({
                'schemaVersion': exportSchemaVersion,
                'packageType': packageTypeExport,
                'grenades': [
                  for (var i = 1; i <= 4; i++)
                    {
                      'uniqueId': 'r19-2-g-$i',
                      'title': 'R19预览道具$i',
                      'type': GrenadeType.smoke,
                      'team': TeamType.t,
                      'mapName': 'Mirage',
                      'layerName': 'Default',
                      'x': 0.2 * i,
                      'y': 0.4,
                      'steps': const [],
                    },
                ],
              }),
              filesToCopy: const [],
              schemaVersion: exportSchemaVersion,
              packageType: packageTypeExport,
            ),
          );
        });
        addTearDown(() async {
          await tester.runAsync(() => _closeAndDeleteDir(tempDir, isar));
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [isarProvider.overrideWithValue(isar)],
              child: MaterialApp(
                builder: (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(
                    size: const Size(900, 425),
                    textScaler: const TextScaler.linear(3.0),
                  ),
                  child: child!,
                ),
                home: ImportPreviewScreen(filePath: pkgPath),
              ),
            ),
          );

          for (var i = 0; i < 80; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump(const Duration(milliseconds: 30));
            if (find.byType(ImportPreviewTypeFilterBar).evaluate().isNotEmpty) {
              break;
            }
          }

          expect(find.byType(ImportPreviewTypeFilterBar), findsOneWidget);
          expect(find.byType(ImportPreviewBottomActionBar), findsOneWidget);

          final scrollRect = tester.getRect(find.byType(CustomScrollView));
          final bottomBarRect =
              tester.getRect(find.byType(ImportPreviewBottomActionBar));
          expect(scrollRect.height, greaterThanOrEqualTo(220.0));
          expect(bottomBarRect.height, lessThanOrEqualTo(120.0));
          expect(scrollRect.bottom, lessThanOrEqualTo(bottomBarRect.top + 1.0));

          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -200),
          );
          await tester.pump();
          expect(find.text('R19预览道具1'), findsOneWidget);
          expect(flutterErrors, isEmpty);
          expect(tester.takeException(), isNull);
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'R19-3 CloudPackagesScreen 在 900x425 @ 3.0x 下主列表视口充足且无溢出',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = const Size(900, 425);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late Directory tempDir;
        late Isar isar;
        late HttpServer server;
        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp('gh_r19_3_cloud_');
          final dbDir = Directory(p.join(tempDir.path, 'db'))..createSync();
          isar = await _openTestIsar(
            dbDir,
            'r19_3_${DateTime.now().microsecondsSinceEpoch}',
          );
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((req) async {
            final indexBytes = utf8.encode(
              jsonEncode({
                'version': 1,
                'packages': [
                  {
                    'id': 'r19-pkg-mirage',
                    'name': 'Mirage 矮屏高字号包',
                    'description': 'Mirage package description',
                    'author': 'Tester',
                    'version': '1.0.0',
                    'updated': '2026-12-03',
                    'map': 'mirage',
                    'url': 'http://127.0.0.1:${server.port}/a.cs2pkg',
                  },
                  {
                    'id': 'r19-pkg-dust2',
                    'name': 'Dust2 矮屏高字号包',
                    'description': 'Dust2 package description',
                    'author': 'Tester',
                    'version': '1.0.0',
                    'updated': '2026-12-03',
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
          await tester.runAsync(() async {
            await server.close(force: true);
            await _closeAndDeleteDir(tempDir, isar);
          });
        });

        final flutterErrors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (details) {
          flutterErrors.add(details);
        };
        try {
          await HttpOverrides.runWithHttpOverrides(() async {
            await tester.pumpWidget(
              ProviderScope(
                overrides: [isarProvider.overrideWithValue(isar)],
                child: MaterialApp(
                  builder: (ctx, child) => MediaQuery(
                    data: MediaQuery.of(ctx).copyWith(
                      size: const Size(900, 425),
                      textScaler: const TextScaler.linear(3.0),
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
              await tester.pump(const Duration(milliseconds: 25));
              if (find.text('Mirage 矮屏高字号包').evaluate().isNotEmpty) break;
            }
            expect(find.text('Mirage 矮屏高字号包'), findsOneWidget);
            expect(find.byType(TextField), findsOneWidget);
            expect(find.byType(FilterChip), findsWidgets);

            final scrollRect = tester.getRect(find.byType(CustomScrollView));
            expect(scrollRect.height, greaterThanOrEqualTo(300.0));

            await tester.drag(
              find.byType(CustomScrollView),
              const Offset(0, -320),
            );
            await tester.pump();
            expect(find.text('Dust2 矮屏高字号包'), findsOneWidget);
            expect(flutterErrors, isEmpty);
            expect(tester.takeException(), isNull);
          }, _R19DirectHttpOverrides());
        } finally {
          FlutterError.onError = prevOnError;
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );
  });
}

class _ThrowWriteTxnIsar implements Isar {
  final Isar _inner;
  final bool Function() shouldThrow;
  final String? directoryOverride;

  _ThrowWriteTxnIsar(
    this._inner, {
    required this.shouldThrow,
    required this.directoryOverride,
  });

  @override
  IsarCollection<T> collection<T>() => _inner.collection<T>();

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) async {
    if (shouldThrow()) {
      throw StateError('模拟数据库写入失败');
    }
    return _inner.writeTxn(callback, silent: silent);
  }

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get name => _inner.name;

  @override
  String? get directory => directoryOverride ?? _inner.directory;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PageGateWriteTxnIsar implements Isar {
  final Isar _inner;
  final Future<void> Function() onWriteTxn;

  _PageGateWriteTxnIsar(this._inner, {required this.onWriteTxn});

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

class _DelayedUiFilePicker extends FilePicker {
  Completer<FilePickerResult?>? _pending;
  int pickCount = 0;

  void startPending() {
    _pending = Completer<FilePickerResult?>();
  }

  void complete(FilePickerResult? result) {
    final p = _pending;
    if (p != null && !p.isCompleted) {
      p.complete(result);
    }
  }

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
  }) {
    pickCount++;
    return _pending?.future ?? Future<FilePickerResult?>.value(null);
  }
}

class _MockCloudPackagesHttpClient implements HttpClient {
  final Completer<void> downloadGate;

  _MockCloudPackagesHttpClient(this.downloadGate);

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _MockCloudHttpRequest(url, downloadGate);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MockCloudHttpRequest(url, downloadGate);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockCloudHttpRequest implements HttpClientRequest {
  final Uri url;
  final Completer<void> downloadGate;
  final HttpHeaders _headers = _MockCloudHttpHeaders();

  _MockCloudHttpRequest(this.url, this.downloadGate);

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() async =>
      _MockCloudHttpResponse(url, downloadGate);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockCloudHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  final Uri url;
  final Completer<void> downloadGate;

  _MockCloudHttpResponse(this.url, this.downloadGate);

  @override
  int get statusCode => HttpStatus.ok;

  @override
  HttpHeaders get headers => _MockCloudHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  String get reasonPhrase => 'OK';

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  int get contentLength => url.path.endsWith('index.json') ? -1 : 1024;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    if (url.path.endsWith('index.json')) {
      final bytes = utf8.encode(jsonEncode({
        'version': 1,
        'packages': [
          {
            'id': 'pkg-cloud-1',
            'name': 'CloudPkg1',
            'description': 'Test pkg',
            'author': 'Tester',
            'version': '1.0.0',
            'updated': '2026-01-01',
            'url': 'https://example.com/pkg1.cs2pkg',
          },
        ],
      }));
      return Stream<List<int>>.fromIterable([bytes]).listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
    }
    final controller = StreamController<List<int>>();
    controller.add([1, 2, 3]);
    downloadGate.future.then((_) {
      if (!controller.isClosed) controller.close();
    });
    return controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockCloudHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _values.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _values.forEach(action);
  }

  @override
  String? value(String name) => _values[name.toLowerCase()]?.firstOrNull;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
  Object? Function(int playerId, DataSource dataSource)? createErrorBuilder;
  Completer<void>? Function(int playerId)? disposeGateBuilder;
  Completer<void>? Function(int playerId, DataSource dataSource)?
      createGateBuilder;

  void emitError(int playerId, Object error) {
    final ctrl = _streams[playerId];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.addError(error);
    }
  }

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
    final err = createErrorBuilder?.call(id, dataSource);
    if (err != null) {
      throw err;
    }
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

class _CountingNavigatorObserver extends NavigatorObserver {
  int pushedCount = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) {
      pushedCount++;
    }
    super.didPush(route, previousRoute);
  }
}

class _MockLongTagCloudHttpClient implements HttpClient {
  final Completer<void> downloadGate;

  _MockLongTagCloudHttpClient(this.downloadGate);

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _MockLongTagCloudRequest(url, downloadGate);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MockLongTagCloudRequest(url, downloadGate);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockLongTagCloudRequest implements HttpClientRequest {
  final Uri url;
  final Completer<void> downloadGate;
  final HttpHeaders _headers = _MockCloudHttpHeaders();

  _MockLongTagCloudRequest(this.url, this.downloadGate);

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() async =>
      _MockLongTagCloudResponse(url, downloadGate);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockLongTagCloudResponse extends Stream<List<int>>
    implements HttpClientResponse {
  final Uri url;
  final Completer<void> downloadGate;

  _MockLongTagCloudResponse(this.url, this.downloadGate);

  @override
  int get statusCode => HttpStatus.ok;

  @override
  HttpHeaders get headers => _MockCloudHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  String get reasonPhrase => 'OK';

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  int get contentLength => -1;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final bytes = utf8.encode(jsonEncode({
      'version': 1,
      'packages': [
        {
          'id': 'pkg-long-tag',
          'name': 'LongTagPkg',
          'description': 'Test pkg with very long metadata tags',
          'author': 'VeryLongAuthorNameExceedingNarrowCardWidth_1234567890',
          'version': '1.0.0-alpha.beta.gamma.very.long.version',
          'updated': '2026-11-28-very-long-updated-timestamp',
          'url': 'https://example.com/long.cs2pkg',
        },
      ],
    }));
    return Stream<List<int>>.fromIterable([bytes]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ErrorCloudHttpClient implements HttpClient {
  int requestCount = 0;
  final void Function(Uri url)? onRequest;

  _ErrorCloudHttpClient({this.onRequest});

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requestCount++;
    onRequest?.call(url);
    return _ErrorCloudHttpRequest();
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    requestCount++;
    onRequest?.call(url);
    return _ErrorCloudHttpRequest();
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ErrorCloudHttpRequest implements HttpClientRequest {
  final HttpHeaders _headers = _MockCloudHttpHeaders();

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  @override
  int contentLength = -1;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() async => _ErrorCloudHttpResponse();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ErrorCloudHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.internalServerError;

  @override
  HttpHeaders get headers => _MockCloudHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => false;

  @override
  String get reasonPhrase => 'Internal Server Error';

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  int get contentLength => 0;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return const Stream<List<int>>.empty().listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _R58GateIsar implements Isar {
  final Isar _inner;
  final Future<void> Function()? onTagsFindAll;
  int writeTxnCount = 0;

  _R58GateIsar(this._inner, {this.onTagsFindAll});

  @override
  IsarCollection<T> collection<T>() {
    final col = _inner.collection<T>();
    if (T == Tag && onTagsFindAll != null) {
      return _R58GateCollection<T>(col, onFindAll: onTagsFindAll!);
    }
    return col;
  }

  @override
  Future<T> writeTxn<T>(
    Future<T> Function() callback, {
    bool silent = false,
  }) {
    writeTxnCount++;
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

class _R58GateCollection<OBJ> extends IsarCollection<OBJ> {
  final IsarCollection<OBJ> _inner;
  final Future<void> Function() onFindAll;

  _R58GateCollection(this._inner, {required this.onFindAll});

  @override
  Isar get isar => _inner.isar;

  @override
  CollectionSchema<OBJ> get schema => _inner.schema;

  @override
  Future<List<OBJ?>> getAll(List<Id> ids) => _inner.getAll(ids);

  @override
  List<OBJ?> getAllSync(List<Id> ids) => _inner.getAllSync(ids);

  @override
  Future<List<Id>> putAll(List<OBJ> objects) => _inner.putAll(objects);

  @override
  List<Id> putAllSync(List<OBJ> objects, {bool saveLinks = true}) =>
      _inner.putAllSync(objects, saveLinks: saveLinks);

  @override
  Future<int> deleteAll(List<Id> ids) => _inner.deleteAll(ids);

  @override
  int deleteAllSync(List<Id> ids) => _inner.deleteAllSync(ids);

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
    final q = _inner.buildQuery<R>(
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
    return _R58GateQuery<R>(q, onFindAll: onFindAll);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _R58GateQuery<T> extends Query<T> {
  final Query<T> _inner;
  final Future<void> Function() onFindAll;

  _R58GateQuery(this._inner, {required this.onFindAll});

  @override
  Isar get isar => _inner.isar;

  @override
  Future<T?> findFirst() => _inner.findFirst();

  @override
  T? findFirstSync() => _inner.findFirstSync();

  @override
  Future<List<T>> findAll() async {
    await onFindAll();
    return _inner.findAll();
  }

  @override
  List<T> findAllSync() => _inner.findAllSync();

  @override
  Future<R?> aggregate<R>(AggregationOp op) => _inner.aggregate<R>(op);

  @override
  R? aggregateSync<R>(AggregationOp op) => _inner.aggregateSync<R>(op);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _R58CloseOnGrenadeGetIsar implements Isar {
  final Isar _inner;

  _R58CloseOnGrenadeGetIsar(this._inner);

  @override
  IsarCollection<T> collection<T>() {
    final col = _inner.collection<T>();
    if (T == Grenade) {
      return _R58CloseOnGetGrenadeCollection(
        col as IsarCollection<Grenade>,
        _inner,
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

class _R58CloseOnGetGrenadeCollection implements IsarCollection<Grenade> {
  final IsarCollection<Grenade> _inner;
  final Isar _isar;

  _R58CloseOnGetGrenadeCollection(this._inner, this._isar);

  @override
  Isar get isar => _inner.isar;

  @override
  Future<Grenade?> get(Id id) async {
    if (_isar.isOpen) {
      await _isar.close();
    }
    return _inner.get(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CountingCloudHttpClient implements HttpClient {
  final HttpClient _inner;
  final void Function(Uri url) onRequest;

  _CountingCloudHttpClient(this._inner, {required this.onRequest});

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    onRequest(url);
    return _inner.getUrl(url);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    onRequest(url);
    return _inner.openUrl(method, url);
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeR63ReceiveController extends LanSyncReceiveController {
  final List<LanIncomingTransferRequest> _fakeIncoming;
  final List<LanReceivedPackageTask> _fakeTasks;

  _FakeR63ReceiveController({
    required super.isar,
    required List<LanIncomingTransferRequest> incoming,
    required List<LanReceivedPackageTask> tasks,
  })  : _fakeIncoming = incoming,
        _fakeTasks = tasks;

  @override
  bool get isRunning => true;

  @override
  int? get port => 19090;

  @override
  List<String> get localIps => const ['192.168.1.10'];

  @override
  List<LanIncomingTransferRequest> get incomingRequests => _fakeIncoming;

  @override
  List<LanReceivedPackageTask> get tasks => _fakeTasks;
}

class _R19DirectHttpOverrides extends HttpOverrides {}
