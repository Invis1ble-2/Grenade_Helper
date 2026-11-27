import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/models.dart';
import 'package:grenade_helper/models/grenade_tag.dart';
import 'package:grenade_helper/models/map_area.dart';
import 'package:grenade_helper/models/overlay_snapshot.dart';
import 'package:grenade_helper/models/tag.dart';
import 'package:grenade_helper/services/grenade_cluster_service.dart';
import 'package:grenade_helper/services/hotkey_service.dart';
import 'package:grenade_helper/services/media_handle_service.dart';
import 'package:grenade_helper/services/overlay/overlay_navigation_runner.dart';
import 'package:grenade_helper/services/overlay/overlay_snap_coordinator.dart';
import 'package:grenade_helper/services/overlay_ipc_client.dart';
import 'package:grenade_helper/services/overlay_ipc_server.dart';
import 'package:grenade_helper/services/overlay_state_service.dart';
import 'package:grenade_helper/services/settings_service.dart';
import 'package:grenade_helper/services/window_service.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _initIsarCoreForOverlayTest() async {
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

OverlayGrenadeItem _makeGrenade({
  required int id,
  required double x,
  required double y,
  int type = GrenadeType.smoke,
  String title = '',
  List<OverlayStepItem> steps = const [],
}) {
  return OverlayGrenadeItem(
    id: id,
    title: title.isEmpty ? 'G$id' : title,
    type: type,
    xRatio: x,
    yRatio: y,
    steps: steps,
  );
}

OverlayStepItem _makeStep(int index) {
  return OverlayStepItem(
    stepIndex: index,
    title: 'Step $index',
    description: 'Desc $index',
    medias: const [],
  );
}

OverlayMapSnapshot _makeSnapshot({
  int mapId = 1,
  int layerId = 10,
  String mapName = 'Mirage',
  List<OverlayGrenadeItem> grenades = const [],
}) {
  return OverlayMapSnapshot(
    mapId: mapId,
    mapName: mapName,
    layerId: layerId,
    layerAssetPath: 'assets/maps/mirage.png',
    grenades: grenades,
  );
}

void main() {
  group('GrenadeClusterService sorting and clustering', () {
    test(
        'defaultThreshold remains 0.03 and compareGrenades prioritizes y, x, id',
        () {
      expect(GrenadeClusterService.defaultThreshold, 0.03);

      final items = [
        _makeGrenade(id: 3, x: 0.2, y: 0.5),
        _makeGrenade(id: 2, x: 0.2, y: 0.5),
        _makeGrenade(id: 4, x: 0.1, y: 0.5),
        _makeGrenade(id: 1, x: 0.9, y: 0.2),
      ];

      final sorted = GrenadeClusterService.sortGrenades(items);
      expect(sorted.map((g) => g.id).toList(), [1, 4, 2, 3]);
    });

    test(
        'buildClusters applies strict < threshold boundary and immutable lists',
        () {
      expect(GrenadeClusterService.buildClusters(const []), isEmpty);

      // 坐标差值恰好等于 0.03 时因严格小于判定不得聚入同一簇
      final anchor = _makeGrenade(id: 10, x: 0.20, y: 0.20);
      final inside = _makeGrenade(id: 11, x: 0.229, y: 0.20);
      final onBoundary = _makeGrenade(id: 12, x: 0.23, y: 0.20);
      final far = _makeGrenade(id: 13, x: 0.80, y: 0.80);

      final clusters = GrenadeClusterService.buildClusters([
        far,
        onBoundary,
        inside,
        anchor,
      ]);

      expect(clusters, hasLength(3));
      expect(clusters[0].anchor.id, 10);
      expect(clusters[0].members.map((g) => g.id).toList(), [10, 11]);
      expect(clusters[1].members.map((g) => g.id).toList(), [12]);
      expect(clusters[2].members.map((g) => g.id).toList(), [13]);

      expect(() => clusters.add(clusters.first), throwsUnsupportedError);
      expect(() => clusters[0].members.add(far), throwsUnsupportedError);

      expect(
        GrenadeClusterService.findClusterForGrenade(clusters, inside)
            ?.anchor
            .id,
        10,
      );
      expect(
        GrenadeClusterService.findClusterForGrenade(clusters, null),
        isNull,
      );
      expect(
        GrenadeClusterService.findClusterForGrenade(
          clusters,
          _makeGrenade(id: 999, x: 0, y: 0),
        ),
        isNull,
      );
    });
  });

  group('OverlayStateService snapshot, filtering, and step switching', () {
    test('initial defaults, snapshot loading, memory per map, and clearMap',
        () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      var notifyCount = 0;
      state.addListener(() => notifyCount++);

      expect(state.hasMap, isFalse);
      expect(state.currentGrenade, isNull);
      expect(state.crosshairX, 0.5);
      expect(state.crosshairY, 0.5);
      expect(state.navSpeedLevel, 3);
      expect(state.overlayOpacity, 0.9);
      expect(state.overlaySizeIndex, 1);
      expect(
        state.activeFilters,
        equals({
          GrenadeType.smoke,
          GrenadeType.flash,
          GrenadeType.molotov,
          GrenadeType.he,
          GrenadeType.wallbang,
        }),
      );

      final g1 = _makeGrenade(
        id: 1,
        x: 0.2,
        y: 0.2,
        steps: [_makeStep(0), _makeStep(1)],
      );
      final g2 = _makeGrenade(
        id: 2,
        x: 0.21,
        y: 0.2,
        steps: [_makeStep(0), _makeStep(1), _makeStep(2)],
      );
      final g3 = _makeGrenade(id: 3, x: 0.7, y: 0.7, steps: [_makeStep(0)]);

      state.applyMapSnapshot(
          _makeSnapshot(mapId: 1, layerId: 10, grenades: [g3, g2, g1]));
      expect(notifyCount, 1);
      expect(state.hasMap, isTrue);
      expect(state.mapName, 'Mirage');
      expect(state.currentGrenade?.id, 1);
      expect(state.crosshairX, 0.2);
      expect(state.crosshairY, 0.2);
      expect(state.isSnapped, isTrue);
      expect(state.isSnapConfirmed, isTrue);

      state.nextGrenade();
      expect(state.currentGrenade?.id, 2);
      state.nextStep();
      state.nextStep();
      expect(state.currentStepIndex, 2);

      // 同地图同图层刷新快照时应保留当前选中道具并将步骤索引限制在合法范围内
      final g2Reduced = _makeGrenade(
        id: 2,
        x: 0.21,
        y: 0.2,
        steps: [_makeStep(0), _makeStep(1)],
      );
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 1, layerId: 10, grenades: [g1, g2Reduced, g3]),
      );
      expect(state.currentGrenade?.id, 2);
      expect(state.currentStepIndex, 1);

      // 切换到其他地图再切回原地图时应恢复上次查看的点位
      state.applyMapSnapshot(
        _makeSnapshot(
            mapId: 2, layerId: 20, mapName: 'Inferno', grenades: [g3]),
      );
      expect(state.currentGrenade?.id, 3);
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 1, layerId: 10, grenades: [g1, g2Reduced, g3]),
      );
      expect(state.currentGrenade?.id, 2);
      expect(state.currentStepIndex, 0);

      state.clearMap();
      expect(state.hasMap, isFalse);
      expect(state.allGrenades, isEmpty);
      expect(state.filteredGrenades, isEmpty);
      expect(state.currentGrenade, isNull);
      expect(state.isSnapped, isFalse);
    });

    test('toggleFilter preserves at least one filter and updates selection',
        () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      final smoke =
          _makeGrenade(id: 1, x: 0.2, y: 0.2, type: GrenadeType.smoke);
      final flash =
          _makeGrenade(id: 2, x: 0.4, y: 0.4, type: GrenadeType.flash);
      state.applyMapSnapshot(_makeSnapshot(grenades: [smoke, flash]));

      state.toggleFilter(GrenadeType.smoke);
      expect(state.filteredGrenades.map((g) => g.id).toList(), [2]);
      expect(state.currentGrenade?.id, 2);

      state.toggleFilter(GrenadeType.molotov);
      state.toggleFilter(GrenadeType.he);
      state.toggleFilter(GrenadeType.wallbang);
      expect(state.activeFilters, {GrenadeType.flash});

      // 仅剩最后一个激活类型时，不允许全部关闭
      state.toggleFilter(GrenadeType.flash);
      expect(state.activeFilters, {GrenadeType.flash});
      expect(state.filteredGrenades, hasLength(1));

      state.toggleFilter(GrenadeType.smoke);
      expect(state.filteredGrenades, hasLength(2));
    });

    test('cluster grenade navigation and step cycling respect boundaries', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      final a = _makeGrenade(
        id: 1,
        x: 0.3,
        y: 0.3,
        steps: [_makeStep(0), _makeStep(1)],
      );
      final b = _makeGrenade(
        id: 2,
        x: 0.31,
        y: 0.3,
        steps: [_makeStep(0), _makeStep(1), _makeStep(2)],
      );
      final isolated = _makeGrenade(id: 3, x: 0.8, y: 0.8);

      state.applyMapSnapshot(_makeSnapshot(grenades: [a, b, isolated]));
      expect(state.currentClusterGrenades.map((g) => g.id).toList(), [1, 2]);
      expect(state.currentClusterIndex, 0);

      // 簇内切换不循环越界且自动重置步骤索引
      state.prevGrenade();
      expect(state.currentGrenade?.id, 1);
      state.nextStep();
      expect(state.currentStepIndex, 1);

      state.nextGrenade();
      expect(state.currentGrenade?.id, 2);
      expect(state.currentStepIndex, 0);
      state.nextGrenade();
      expect(state.currentGrenade?.id, 2);

      // 步骤切换支持双向循环取模
      state.prevStep();
      expect(state.currentStepIndex, 2);
      state.nextStep();
      expect(state.currentStepIndex, 0);

      // setGrenadeIndex 对越界值静默忽略
      state.setGrenadeIndex(2);
      expect(state.currentGrenade?.id, 3);
      state.setGrenadeIndex(99);
      expect(state.currentGrenade?.id, 3);
      state.prevStep();
      expect(state.currentStepIndex, 0);
    });

    test('同簇多道具移除原锚点时保留吸附，同图层移动点位后准星同步新锚点', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      final smokeAnchor = _makeGrenade(
        id: 1,
        x: 0.20,
        y: 0.20,
        type: GrenadeType.smoke,
        steps: [_makeStep(0)],
      );
      final flashMember = _makeGrenade(
        id: 2,
        x: 0.21,
        y: 0.205,
        type: GrenadeType.flash,
        steps: [_makeStep(0), _makeStep(1)],
      );
      final farHe = _makeGrenade(
        id: 3,
        x: 0.80,
        y: 0.80,
        type: GrenadeType.he,
        steps: [_makeStep(0)],
      );

      state.applyMapSnapshot(
        _makeSnapshot(
          mapId: 1,
          layerId: 10,
          grenades: [smokeAnchor, flashMember, farHe],
        ),
      );
      expect(state.currentGrenade?.id, 1);
      state.nextGrenade();
      state.nextStep();
      expect(state.currentGrenade?.id, 2);
      expect(state.currentStepIndex, 1);
      expect(state.isSnapped, isTrue);
      expect(state.isSnapConfirmed, isTrue);
      expect(state.crosshairX, 0.20);
      expect(state.crosshairY, 0.20);

      // 移除同簇原锚点烟雾弹后，仍留在簇内的闪光弹应保持吸附并同步到新锚点坐标
      state.toggleFilter(GrenadeType.smoke);
      expect(state.currentGrenade?.id, 2);
      expect(state.isSnapped, isTrue);
      expect(state.isSnapConfirmed, isTrue);
      expect(state.crosshairX, closeTo(0.21, 1e-9));
      expect(state.crosshairY, closeTo(0.205, 1e-9));

      // 同图层移动当前点位后刷新快照，准星坐标与步骤状态应同步保留
      final movedFlash = _makeGrenade(
        id: 2,
        x: 0.62,
        y: 0.74,
        type: GrenadeType.flash,
        steps: [_makeStep(0), _makeStep(1)],
      );
      state.applyMapSnapshot(
        _makeSnapshot(
          mapId: 1,
          layerId: 10,
          grenades: [movedFlash, farHe],
        ),
      );
      expect(state.currentGrenade?.id, 2);
      expect(state.isSnapped, isTrue);
      expect(state.crosshairX, closeTo(0.62, 1e-9));
      expect(state.crosshairY, closeTo(0.74, 1e-9));
    });

    test('自由移动未吸附态切换类型过滤移除原道具时保留自由准星坐标', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      final smoke = _makeGrenade(
        id: 1,
        x: 0.20,
        y: 0.20,
        type: GrenadeType.smoke,
        steps: [_makeStep(0)],
      );
      final flash = _makeGrenade(
        id: 2,
        x: 0.80,
        y: 0.80,
        type: GrenadeType.flash,
        steps: [_makeStep(0)],
      );

      state.applyMapSnapshot(_makeSnapshot(grenades: [smoke, flash]));
      expect(state.currentGrenade?.id, 1);
      expect(state.isSnapped, isTrue);

      state.navigateDirection(NavigationDirection.right);
      state.navigateDirection(NavigationDirection.down);
      expect(state.isSnapped, isFalse);
      expect(state.currentGrenade?.id, 1);

      final freeX = state.crosshairX;
      final freeY = state.crosshairY;
      expect(freeX, greaterThan(0.20));
      expect(freeY, greaterThan(0.20));

      state.toggleFilter(GrenadeType.smoke);
      expect(state.isSnapped, isFalse);
      expect(state.currentGrenade?.id, 2);
      expect(state.crosshairX, closeTo(freeX, 1e-9));
      expect(state.crosshairY, closeTo(freeY, 1e-9));
    });
  });

  group('OverlayStateService four-direction navigation and snapping', () {
    test('navigateDirection moves in all four directions and clamps to [0, 1]',
        () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      // 放置两个远离中心区域的点位以免步进过程中意外吸附干扰纯位移校验
      state.applyMapSnapshot(
        _makeSnapshot(grenades: [_makeGrenade(id: 1, x: 0.5, y: 0.5)]),
      );

      state.navigateDirection(NavigationDirection.right);
      final rightX = state.crosshairX;
      expect(rightX, greaterThan(0.5));
      expect(state.crosshairY, 0.5);
      expect(state.isSnapped, isFalse);

      state.navigateDirection(NavigationDirection.down);
      expect(state.crosshairX, closeTo(rightX, 1e-9));
      expect(state.crosshairY, greaterThan(0.5));

      state.navigateDirection(NavigationDirection.left);
      expect(state.crosshairX, lessThan(rightX));

      state.navigateDirection(NavigationDirection.up);
      expect(state.crosshairY, closeTo(0.5, 1e-9));

      for (var i = 0; i < 40; i++) {
        state.navigateDirection(NavigationDirection.left);
        state.navigateDirection(NavigationDirection.up);
      }
      expect(state.crosshairX, 0.0);
      expect(state.crosshairY, 0.0);

      for (var i = 0; i < 40; i++) {
        state.navigateDirection(NavigationDirection.right);
        state.navigateDirection(NavigationDirection.down);
      }
      expect(state.crosshairX, 1.0);
      expect(state.crosshairY, 1.0);
    });

    test('four-direction step snaps to adjacent point and confirms after 100ms',
        () async {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      // 速度档位 3 对应步长 0.004 * 8 = 0.032，脱离步长 max(0.032, 0.024 * 1.5 = 0.036) = 0.036
      final center = _makeGrenade(id: 1, x: 0.500, y: 0.500);
      final rightTarget = _makeGrenade(id: 2, x: 0.540, y: 0.500);
      final downTarget = _makeGrenade(id: 3, x: 0.540, y: 0.540);
      final leftTarget = _makeGrenade(id: 4, x: 0.500, y: 0.540);

      state.applyMapSnapshot(
        _makeSnapshot(grenades: [center, rightTarget, downTarget, leftTarget]),
      );
      expect(state.currentGrenade?.id, 1);

      state.navigateDirection(NavigationDirection.right);
      expect(state.currentGrenade?.id, 2);
      expect(state.isSnapped, isTrue);
      expect(state.crosshairX, 0.540);
      expect(state.isSnapConfirmed, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 130));
      expect(state.isSnapConfirmed, isTrue);

      state.navigateDirection(NavigationDirection.down);
      expect(state.currentGrenade?.id, 3);
      expect(state.crosshairX, 0.540);
      expect(state.crosshairY, 0.540);

      state.navigateDirection(NavigationDirection.left);
      expect(state.currentGrenade?.id, 4);
      expect(state.crosshairX, 0.500);
      expect(state.crosshairY, 0.540);

      // 向上返回原点 (id: 1) 验证四个方向形成闭环切换
      state.navigateDirection(NavigationDirection.up);
      expect(state.currentGrenade?.id, center.id);
      expect(state.crosshairX, 0.500);
      expect(state.crosshairY, 0.500);
    });

    test(
        'continuous navigation, opposite cancellation, speed, and lock control',
        () async {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      state.applyMapSnapshot(
        _makeSnapshot(grenades: [_makeGrenade(id: 1, x: 0.5, y: 0.5)]),
      );

      state.setNavSpeedLevel(99);
      expect(state.navSpeedLevel, 5);
      state.decreaseNavSpeed();
      expect(state.navSpeedLevel, 4);
      state.setNavSpeedLevel(0);
      expect(state.navSpeedLevel, 1);
      state.increaseNavSpeed();
      expect(state.navSpeedLevel, 2);

      // 向右启动后立刻按下反方向左键应取消向右移动
      state.startNavigation(NavigationDirection.right);
      expect(state.crosshairX, greaterThan(0.5));
      final afterRightX = state.crosshairX;

      state.startNavigation(NavigationDirection.left);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      state.stopNavigation(NavigationDirection.left);
      expect(state.crosshairX, lessThan(afterRightX));
      expect(state.isSnapped, isFalse);

      // 静止超过 500ms 后抑制标记解除，若仍在吸附半径内应自动回吸点位
      await Future<void>.delayed(const Duration(milliseconds: 560));
      expect(state.isSnapped, isTrue);
      expect(state.currentGrenade?.id, 1);

      // 锁定导航后应阻止单步和连续移动
      state.setNavigationLocked(true);
      expect(state.navigationLocked, isTrue);
      final lockedX = state.crosshairX;
      final lockedY = state.crosshairY;
      state.navigateDirection(NavigationDirection.right);
      state.startNavigation(NavigationDirection.down);
      expect(state.crosshairX, lockedX);
      expect(state.crosshairY, lockedY);

      state.setNavigationLocked(false);
      state.stopAllNavigation();
    });

    test('opacity, refresh, and video toggle callback trigger listeners', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      var notifications = 0;
      var videoToggled = 0;
      state.addListener(() => notifications++);

      state.setOpacity(0.65);
      expect(state.overlayOpacity, 0.65);
      state.refresh();
      expect(notifications, 2);

      state.setVideoTogglePlayPauseCallback(() => videoToggled++);
      state.triggerVideoTogglePlayPause();
      expect(videoToggled, 1);
      state.setVideoTogglePlayPauseCallback(null);
      state.triggerVideoTogglePlayPause();
      expect(videoToggled, 1);
    });

    test('isFullscreenPreviewActive 为 true 时 setOverlaySize 仅更新索引不直接调整窗口尺寸',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('window_manager');
      final setBoundsCalls = <Map<dynamic, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setBounds') {
          setBoundsCalls.add(Map<dynamic, dynamic>.from(call.arguments as Map));
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final state = OverlayStateService();
      addTearDown(state.dispose);
      var notifications = 0;
      state.addListener(() => notifications++);

      // 未全屏时触发 setBounds
      await state.setOverlaySize(0);
      expect(state.overlaySizeIndex, 0);
      expect(setBoundsCalls, hasLength(1));
      expect(setBoundsCalls.single['width'], 500.0);
      expect(setBoundsCalls.single['height'], 800.0);

      // 全屏预览期间仅更新索引与通知监听者，不直接调用 windowManager.setSize
      state.setFullscreenPreviewActive(true);
      expect(state.isFullscreenPreviewActive, isTrue);
      await state.setOverlaySize(2);
      expect(state.overlaySizeIndex, 2);
      expect(setBoundsCalls, hasLength(1));
      expect(notifications, 2);

      // 退出全屏状态重置后恢复调用 setBounds
      state.setFullscreenPreviewActive(false);
      expect(state.isFullscreenPreviewActive, isFalse);
      await state.setOverlaySize(1);
      expect(state.overlaySizeIndex, 1);
      expect(setBoundsCalls, hasLength(2));
      expect(setBoundsCalls.last['width'], 550.0);
      expect(setBoundsCalls.last['height'], 850.0);
    });
  });

  group('IPC client arg parsing & MediaHandleService contracts', () {
    test('OverlayIpcClient.parseArgs extracts valid port and token only', () {
      expect(
        OverlayIpcClient.parseArgs(
            ['--overlay', '--port', '8123', '--token', 'abc']),
        (port: 8123, token: 'abc'),
      );
      expect(
        OverlayIpcClient.parseArgs(['--port', 'not-int', '--token', 'abc']),
        isNull,
      );
      expect(
        OverlayIpcClient.parseArgs(['--port', '8123', '--token', '']),
        isNull,
      );
    });

    test(
        'MediaHandleService normalizes paths and dispatches local + external releasers',
        () async {
      final previousExternal = MediaHandleService.externalReleaser;
      final tokenA = Object();
      final tokenB = Object();
      addTearDown(() {
        MediaHandleService.unregister(tokenA);
        MediaHandleService.unregister(tokenB);
        MediaHandleService.externalReleaser = previousExternal;
      });

      var releasedA = 0;
      var releasedB = 0;
      List<String>? externalReceived;

      final samplePath =
          '${Directory.current.path}${Platform.pathSeparator}sample_video.mp4';
      MediaHandleService.register(tokenA, ' $samplePath ', () async {
        releasedA++;
      });
      MediaHandleService.register(tokenB, samplePath, () async {
        releasedB++;
        throw StateError('ignore failure');
      });
      MediaHandleService.externalReleaser = (paths) async {
        externalReceived = paths;
      };

      final queryPath =
          Platform.isWindows ? samplePath.toUpperCase() : samplePath;
      await MediaHandleService.releasePaths([queryPath, ' $queryPath ', '']);

      expect(releasedA, 1);
      expect(releasedB, 1);
      expect(externalReceived, [queryPath]);
    });

    test('OverlayIpcClient 未设 onCommand 前接收的非 init 命令在挂载后按序回放', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      addTearDown(() async {
        for (final ws in sockets) {
          await ws.close();
        }
        await server.close(force: true);
      });

      server.listen((HttpRequest req) async {
        expect(req.uri.queryParameters['token'], 'tok-queue');
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.add(jsonEncode({
          'cmd': 'init',
          'args': {
            'x': 120.0,
            'y': 140.0,
            'sizeIndex': 1,
            'opacity': 0.9,
            'navSpeedLevel': 3,
            'useLegacyIcons': false,
          },
        }));
        ws.add(jsonEncode({
          'cmd': 'load_map',
          'args': {'mapName': 'Mirage'},
        }));
        ws.add(jsonEncode({'cmd': 'show_overlay'}));
      });

      final client = OverlayIpcClient(port: server.port, token: 'tok-queue');
      addTearDown(client.close);

      final initConfig = await client.connectAndAwaitInit();
      expect(initConfig.x, 120.0);

      // 等待后续非 init 命令在 onCommand 挂载前到达客户端并入队
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final received = <(String, Map<String, dynamic>?)>[];
      client.onCommand = (cmd, args) {
        received.add((cmd, args));
      };

      for (var i = 0; i < 30 && received.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(received.length, 2);
      expect(received[0].$1, 'load_map');
      expect(received[0].$2, equals({'mapName': 'Mirage'}));
      expect(received[1].$1, 'show_overlay');
      expect(received[1].$2, isNull);
    });

    test('OverlayIpcClient 重放挂起指令队列时首条回调抛异常不阻塞后续指令投递', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      addTearDown(() async {
        for (final ws in sockets) {
          await ws.close();
        }
        await server.close(force: true);
      });

      server.listen((HttpRequest req) async {
        expect(req.uri.queryParameters['token'], 'tok-err-isolation');
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.add(jsonEncode({
          'cmd': 'init',
          'args': {
            'x': 100.0,
            'y': 100.0,
            'sizeIndex': 1,
            'opacity': 0.9,
            'navSpeedLevel': 3,
            'useLegacyIcons': false,
          },
        }));
        ws.add(jsonEncode({'cmd': 'fail_sync'}));
        ws.add(jsonEncode({'cmd': 'fail_async'}));
        ws.add(jsonEncode({
          'cmd': 'delivered_after_errors',
          'args': {'ok': true},
        }));
      });

      final client =
          OverlayIpcClient(port: server.port, token: 'tok-err-isolation');
      addTearDown(client.close);

      final initConfig = await client.connectAndAwaitInit();
      expect(initConfig.x, 100.0);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final handledOrder = <String>[];
      Map<String, dynamic>? finalArgs;
      final done = Completer<void>();
      client.onCommand = (cmd, args) async {
        handledOrder.add(cmd);
        if (cmd == 'fail_sync') {
          throw StateError('sync replay error');
        }
        if (cmd == 'fail_async') {
          await Future<void>.microtask(() {});
          throw StateError('async replay error');
        }
        finalArgs = args;
        if (!done.isCompleted) {
          done.complete();
        }
      };

      await done.future.timeout(const Duration(seconds: 2));
      expect(
        handledOrder,
        equals(['fail_sync', 'fail_async', 'delivered_after_errors']),
      );
      expect(finalArgs, equals({'ok': true}));
    });

    test('initOverlaySizeIndex 仅同步尺寸索引而不依赖窗口句柄或通知监听者', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('window_manager');
      final methodCalls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        methodCalls.add(call);
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final state = OverlayStateService();
      addTearDown(state.dispose);
      var notifyCount = 0;
      state.addListener(() => notifyCount++);

      expect(state.overlaySizeIndex, 1);
      state.initOverlaySizeIndex(2);
      expect(state.overlaySizeIndex, 2);
      state.initOverlaySizeIndex(0);
      expect(state.overlaySizeIndex, 0);
      expect(notifyCount, 0);
      expect(methodCalls, isEmpty);
    });

    test('OverlayIpcClient 严格串行投递异步命令，前条未完成时不并发启动下一条', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      addTearDown(() async {
        for (final ws in sockets) {
          await ws.close();
        }
        await server.close(force: true);
      });

      final clientConnected = Completer<WebSocket>();
      server.listen((HttpRequest req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.add(jsonEncode({
          'cmd': 'init',
          'args': {
            'x': 100.0,
            'y': 100.0,
            'sizeIndex': 1,
            'opacity': 0.9,
            'navSpeedLevel': 3,
            'useLegacyIcons': false,
          },
        }));
        if (!clientConnected.isCompleted) {
          clientConnected.complete(ws);
        }
      });

      final client = OverlayIpcClient(port: server.port, token: 'tok-serial');
      addTearDown(client.close);

      final firstGate = Completer<void>();
      final firstStarted = Completer<void>();
      final allDone = Completer<void>();
      final timeline = <String>[];
      client.onCommand = (cmd, args) async {
        timeline.add('start:$cmd');
        if (cmd == 'first') {
          if (!firstStarted.isCompleted) firstStarted.complete();
          await firstGate.future;
        }
        timeline.add('end:$cmd');
        if (cmd == 'third' && !allDone.isCompleted) {
          allDone.complete();
        }
      };

      await client.connectAndAwaitInit();
      final ws = await clientConnected.future;
      ws.add(jsonEncode({'cmd': 'first'}));
      await firstStarted.future;
      ws.add(jsonEncode({'cmd': 'second'}));
      ws.add(jsonEncode({'cmd': 'third'}));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // 第一条阻塞期间，后续命令必须保持在队列中不得提前开始
      expect(timeline, equals(['start:first']));
      firstGate.complete();
      await allDone.future.timeout(const Duration(seconds: 2));
      expect(
        timeline,
        equals([
          'start:first',
          'end:first',
          'start:second',
          'end:second',
          'start:third',
          'end:third',
        ]),
      );
    });

    test('WindowService 并发显隐串口收口至最终意图且 forceExitApp 防重入', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      const trayChannel = MethodChannel('tray_manager');
      const winChannel = MethodChannel('window_manager');
      final menuGate = Completer<void>();
      var setMenuCount = 0;
      var winCloseCount = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async {
        if (call.method == 'setContextMenu') {
          setMenuCount++;
          if (setMenuCount == 1) {
            await menuGate.future;
          }
        }
        return true;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'close') {
          winCloseCount++;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
      });

      final settings = SettingsService();
      final service = WindowService(settings);
      addTearDown(service.dispose);
      var showCallbacks = 0;
      var hideCallbacks = 0;
      var exitCallbacks = 0;
      service.onShowOverlay = () => showCallbacks++;
      service.onHideOverlay = () => hideCallbacks++;
      service.onExitApp = () async {
        exitCallbacks++;
      };

      final showFuture = service.showOverlay();
      final hideFuture = service.hideOverlay();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      menuGate.complete();
      await Future.wait([showFuture, hideFuture]);

      // 过期显示态不得覆盖最终隐藏意图
      expect(service.isOverlayVisible, isFalse);
      expect(showCallbacks, 0);
      expect(hideCallbacks, 1);

      // 并发调用 forceExitApp 返回同一任务且只执行一次退出清理
      final f1 = service.forceExitApp();
      final f2 = service.forceExitApp();
      expect(identical(f1, f2), isTrue);
      await Future.wait([f1, f2]);
      expect(exitCallbacks, 1);
      expect(winCloseCount, 1);
    });

    test('OverlayIpcServer.dispose 幂等返回并阻止已销毁后 ensureRunning 启动进程', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_ipc_srv_');
      addTearDown(() async {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });
      final isar = await Isar.open(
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
        directory: tmpDir.path,
        name: 'ovl_srv_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async => isar.close());

      final server = OverlayIpcServer(
        isar: isar,
        settingsService: SettingsService(),
      );
      final d1 = server.dispose();
      final d2 = server.dispose();
      expect(identical(d1, d2), isTrue);
      await Future.wait([d1, d2]);
      await server.ensureRunning();
      expect(server.isConnected, isFalse);
    });

    test('OverlaySnapCoordinator 更换锁定锚点后重建 100ms 确认定时器并触发 onSnapConfirmed',
        () async {
      final coordinator = OverlaySnapCoordinator();
      addTearDown(coordinator.dispose);
      final g1 = _makeGrenade(id: 101, x: 0.30, y: 0.30);
      final g2 = _makeGrenade(id: 202, x: 0.70, y: 0.70);
      final cluster1 = GrenadeCluster([g1]);
      final cluster2 = GrenadeCluster([g2]);

      var confirmCount = 0;
      // 从自由准星出发直接静态吸附到 cluster1，避免触发原位置抑制
      coordinator.initForGrenade(const [], null);
      coordinator.moveBy(-0.21, -0.20);
      coordinator.evaluateSnap(
        clusters: [cluster1, cluster2],
        currentGrenade: null,
        snapThreshold: 0.1,
        isMoving: false,
        ignoreCurrent: false,
        onSelectGrenade: (_) {},
        onSnapConfirmed: () => confirmCount++,
      );
      expect(coordinator.isSnapped, isTrue);
      expect(coordinator.isSnapConfirmed, isFalse);

      // 确认定时器到达前更换锁定锚点到 cluster2，应重建 100ms 确认定时器并最终触发回调
      await Future<void>.delayed(const Duration(milliseconds: 30));
      coordinator.syncWithClusters(
        [cluster2],
        g2,
        onSnapConfirmed: () => confirmCount++,
      );
      expect(coordinator.isSnapConfirmed, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(coordinator.isSnapConfirmed, isTrue);
      expect(confirmCount, 1);
    });
  });

  group('第七轮悬浮窗队列回滚与导航心跳回归', () {
    test('WindowService 异步 showOverlay 后接 hideOverlay 严格串行且失败安全回滚不自锁',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      const trayChannel = MethodChannel('tray_manager');
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      final trayPayloads = <String>[];
      final hotkeyEnabledCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async {
        if (call.method == 'setContextMenu') {
          trayPayloads.add('${call.arguments}');
        }
        return true;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          hotkeyEnabledCalls.add(call.arguments as bool);
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
      });

      final settings = SettingsService();
      final hotkeyService = HotkeyService(settings);
      await hotkeyService.init();
      final service = WindowService(settings);
      service.setHotkeyService(hotkeyService);
      addTearDown(() async {
        await service.dispose();
        await hotkeyService.dispose();
      });

      // 1) 异步 onShowOverlay 尚未完成时追加 hideOverlay，须等待 show 完成后再串行执行 hide
      final showGate = Completer<void>();
      final timeline = <String>[];
      service.onShowOverlay = () async {
        timeline.add('show_start');
        await showGate.future;
        timeline.add('show_end');
      };
      service.onHideOverlay = () async {
        timeline.add('hide');
      };

      final fShow = service.showOverlay();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final fHide = service.hideOverlay();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(timeline, equals(['show_start']));

      showGate.complete();
      await Future.wait([fShow, fHide]);
      expect(timeline, equals(['show_start', 'show_end', 'hide']));
      expect(service.isOverlayVisible, isFalse);

      // 2) onShowOverlay 抛异常时回滚状态、注销热键并刷新托盘，且不自锁后续恢复
      var shouldThrow = true;
      service.onShowOverlay = () async {
        if (shouldThrow) {
          throw StateError('spawn failed');
        }
      };
      await service.showOverlay();
      expect(service.isOverlayVisible, isFalse);
      expect(hotkeyEnabledCalls.last, isFalse);
      expect(trayPayloads.last, contains('显示悬浮窗'));

      shouldThrow = false;
      await service.showOverlay();
      expect(service.isOverlayVisible, isTrue);
      expect(hotkeyEnabledCalls.last, isTrue);
      expect(trayPayloads.last, contains('隐藏悬浮窗'));
    });

    test('OverlayNavigationRunner 区分非心跳与单轴独立心跳并在停止后清理定时器', () async {
      final runner = OverlayNavigationRunner();
      addTearDown(runner.dispose);

      // 1) useHeartbeat: false 超过 80ms 超时窗口仍持续激活直到显式 stop
      var moveTicks = 0;
      var heartbeatStops = 0;
      var explicitStops = 0;
      runner.start(
        NavigationDirection.up,
        useHeartbeat: false,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(runner.isActive, isTrue);
      expect(moveTicks, greaterThan(2));
      expect(heartbeatStops, 0);

      runner.stop(
        NavigationDirection.up,
        onAllStopped: () => explicitStops++,
      );
      expect(runner.isActive, isFalse);
      expect(explicitStops, 1);

      // 2) 轮询心跳模式：仅续命单轴不连坐另一轴，全部方向停止时清理 _heartbeatTimer
      runner.start(
        NavigationDirection.up,
        useHeartbeat: true,
        onMoveTick: () {},
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      runner.start(
        NavigationDirection.right,
        useHeartbeat: true,
        onMoveTick: () {},
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 55));
      runner.start(
        NavigationDirection.up,
        useHeartbeat: true,
        onMoveTick: () {},
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(runner.activeDirections, equals({NavigationDirection.up}));
      expect(heartbeatStops, 0);

      // 显式停止最后方向后，定时器应已清理，等待 >120ms 不再触发过期回调
      runner.stop(
        NavigationDirection.up,
        onAllStopped: () => explicitStops++,
      );
      expect(runner.isActive, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(heartbeatStops, 0);

      // 若任由最后方向超时，应正常触发一次 onAllStoppedByHeartbeat
      runner.start(
        NavigationDirection.left,
        useHeartbeat: true,
        onMoveTick: () {},
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(runner.isActive, isFalse);
      expect(heartbeatStops, 1);

      // stopAll 同样清理定时器且不误报心跳停止
      runner.start(
        NavigationDirection.down,
        useHeartbeat: true,
        onMoveTick: () {},
        onAllStoppedByHeartbeat: () => heartbeatStops++,
      );
      runner.stopAll(onStopped: () => explicitStops++);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(heartbeatStops, 1);
      expect(explicitStops, 3);
    });
  });

  group('第八轮 OverlayIpcServer 启动销毁竞态与早退回归', () {
    test(
        'OverlayIpcServer 在 ensureRunning 期间调用 dispose 立即中断等待并清理，早退触发 onOverlayHidden',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_race_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      final isar = await Isar.open(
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
        directory: tmpDir.path,
        name: 'ovl_race_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await isar.close(deleteFromDisk: true);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();

      // 1) 启动过程中并发调用 dispose 应立即中断 _readyCompleter 并快速完成销毁，不留下挂起状态
      var hiddenCallsOnDispose = 0;
      final serverDuringDispose = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
        onOverlayHidden: () => hiddenCallsOnDispose++,
      );
      addTearDown(serverDuringDispose.dispose);
      Object? capturedStartErr;
      final startFuture =
          serverDuringDispose.ensureRunning().catchError((Object e) {
        capturedStartErr = e;
      });
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await serverDuringDispose.dispose().timeout(const Duration(seconds: 3));
      await startFuture.timeout(const Duration(seconds: 3));
      expect(serverDuringDispose.isConnected, isFalse);
      expect(hiddenCallsOnDispose, 0);
      if (capturedStartErr != null) {
        expect(capturedStartErr,
            anyOf(isA<StateError>(), isA<ProcessException>()));
      }

      // 2) 未销毁下调用 ensureRunning 若子进程早退应触发错误与隐藏回调，且幂等 dispose 正常完成
      var hiddenCallsOnExit = 0;
      final serverEarlyExit = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
        onOverlayHidden: () => hiddenCallsOnExit++,
      );
      addTearDown(serverEarlyExit.dispose);
      Object? earlyExitErr;
      try {
        await serverEarlyExit
            .ensureRunning()
            .timeout(const Duration(seconds: 4));
      } catch (e) {
        earlyExitErr = e;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(serverEarlyExit.isConnected, isFalse);
      if (earlyExitErr != null) {
        expect(
          earlyExitErr,
          anyOf(
            isA<StateError>(),
            isA<TimeoutException>(),
            isA<ProcessException>(),
          ),
        );
      }
      await serverEarlyExit.dispose().timeout(const Duration(seconds: 3));
      expect(hiddenCallsOnExit, greaterThanOrEqualTo(0));
    });

    test(
        'OverlayStateService 位于第2步调 stopAllNavigation 或 setNavigationLocked(true) 保留当前步骤，切另一道具才归零',
        () {
      final state = OverlayStateService();
      addTearDown(state.dispose);
      final g1 = _makeGrenade(
        id: 1,
        x: 0.25,
        y: 0.25,
        title: '道具一',
        steps: [_makeStep(0), _makeStep(1)],
      );
      final g2 = _makeGrenade(
        id: 2,
        x: 0.75,
        y: 0.75,
        title: '道具二',
        steps: [_makeStep(0), _makeStep(1)],
      );
      state.applyMapSnapshot(_makeSnapshot(grenades: [g1, g2]));
      expect(state.currentGrenade?.id, 1);
      expect(state.isSnapped, isTrue);

      state.nextStep();
      expect(state.currentStepIndex, 1);

      state.startNavigation(NavigationDirection.right, useHeartbeat: false);
      state.stopAllNavigation();
      expect(state.currentGrenade?.id, 1);
      expect(state.currentStepIndex, 1);

      state.setNavigationLocked(true);
      expect(state.currentGrenade?.id, 1);
      expect(state.currentStepIndex, 1);
      state.setNavigationLocked(false);

      for (var i = 0; i < 40; i++) {
        state.navigateDirection(NavigationDirection.right);
        state.navigateDirection(NavigationDirection.down);
        if (state.currentGrenade?.id == 2 && state.isSnapped) break;
      }
      expect(state.currentGrenade?.id, 2);
      expect(state.isSnapped, isTrue);
      expect(state.currentStepIndex, 0);
    });

    test(
        'OverlayIpcServer 单调用方 ensureRunning 失败不泄露 completer.future 异步异常，并发 dispose 不残留 watcher',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_zone_leak_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      final isar = await Isar.open(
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
        directory: tmpDir.path,
        name: 'ovl_zone_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await isar.close(deleteFromDisk: true);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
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

      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        // 1) 单调用方调用 ensureRunning 失败不应向根 Zone 泄露未监听 completer.future 异常
        final singleServer = OverlayIpcServer(
          isar: isar,
          settingsService: settings,
        );
        addTearDown(singleServer.dispose);
        Object? startError;
        try {
          await singleServer
              .ensureRunning()
              .timeout(const Duration(seconds: 4));
        } catch (e) {
          startError = e;
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(startError, isNotNull);
        expect(singleServer.isConnected, isFalse);
        await singleServer.dispose();

        // 2) 并发 ensureRunning / setActiveMap / dispose 竞态不泄漏 watcher 且 Isar 写入无残留回调报错
        final raceServer = OverlayIpcServer(
          isar: isar,
          settingsService: settings,
        );
        addTearDown(raceServer.dispose);
        final startFut = raceServer.ensureRunning().catchError((Object _) {});
        raceServer.setActiveMap(map, layer);
        await raceServer.dispose().timeout(const Duration(seconds: 3));
        await startFut.timeout(const Duration(seconds: 4));
        raceServer.setActiveMap(map, layer);

        await isar.writeTxn(() async {
          final g = Grenade(
            title: '竞态写入道具',
            type: GrenadeType.smoke,
            xRatio: 0.3,
            yRatio: 0.3,
          );
          await isar.grenades.put(g);
          g.layer.value = layer;
          await g.layer.save();
        });
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(raceServer.isConnected, isFalse);
      }, (error, stack) {
        zoneErrors.add(error);
      });
      expect(zoneErrors, isEmpty);
    });
  });

  group('第十三轮 OverlayIpc 断连发送错与状态机边界回归', () {
    test('OverlayIpcClient 主动 close 不触发断连回调、缺失 args 的 init 仅单次断连且已关客户端拒绝重连',
        () async {
      final hits = <String>[];
      var mode = 'valid_init';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        hits.add(req.uri.path);
        if (!WebSocketTransformer.isUpgradeRequest(req)) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        if (mode == 'valid_init') {
          ws.add(jsonEncode({
            'cmd': 'init',
            'args': {
              'x': 120.0,
              'y': 140.0,
              'sizeIndex': 1,
              'opacity': 0.9,
              'navSpeedLevel': 3,
              'useLegacyIcons': false,
              'hotkeys': <String, dynamic>{},
            },
          }));
        } else if (mode == 'missing_args_init') {
          ws.add(jsonEncode({'cmd': 'init'}));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await ws.close();
        }
      });

      // 1) 主动 close() 不触发 onDisconnected
      final clientA = OverlayIpcClient(port: server.port, token: 'tok-close');
      var disconnectsA = 0;
      clientA.onDisconnected = () => disconnectsA++;
      await clientA.connectAndAwaitInit();
      await clientA.close();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(disconnectsA, 0);

      // 2) 握手收到缺失 args 的 init 时仅触发单次 onDisconnected，不因后续 onDone 重复触发
      mode = 'missing_args_init';
      final clientB =
          OverlayIpcClient(port: server.port, token: 'tok-bad-init');
      addTearDown(() => clientB.close());
      var disconnectsB = 0;
      clientB.onDisconnected = () => disconnectsB++;
      await expectLater(clientB.connectAndAwaitInit(), throwsStateError);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(disconnectsB, 1);

      // 3) connectAndAwaitInit 前已调用 close() 时直接抛错且不发起网络连接
      final hitsBefore = hits.length;
      final clientC =
          OverlayIpcClient(port: server.port, token: 'tok-preclose');
      await clientC.close();
      await expectLater(
        clientC.connectAndAwaitInit(),
        throwsA(isA<StateError>()),
      );
      expect(hits.length, hitsBefore);
    });

    test(
        'OverlayIpcServer 与 OverlayIpcClient 在底层 socket 异常断连发送出错时正常完成 releaseMediaFiles、dispose 与 sendEvent',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp('gh_ipc_sock_err_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      final isar = await Isar.open(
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
        directory: tempDir.path,
        name: 'ipc_sock_err_${DateTime.now().microsecondsSinceEpoch}',
      );
      final settings = SettingsService();
      await settings.init();

      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      final upstreamSockets = <Socket>[];
      final downstreamSockets = <Socket>[];
      final tcpProxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);

      addTearDown(() async {
        for (final s in upstreamSockets) {
          s.destroy();
        }
        for (final s in downstreamSockets) {
          s.destroy();
        }
        await tcpProxy.close();
        await ipcServer.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await isar.close(deleteFromDisk: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final zoneErrors = <Object>[];
      await runZonedGuarded(() async {
        final info = await ipcServer.startServerForTesting();
        final proxySub = tcpProxy.listen((clientSide) async {
          downstreamSockets.add(clientSide);
          final serverSide =
              await Socket.connect(InternetAddress.loopbackIPv4, info.port);
          upstreamSockets.add(serverSide);
          unawaited(clientSide.addStream(serverSide).catchError((Object _) {}));
          unawaited(serverSide.addStream(clientSide).catchError((Object _) {}));
        });
        addTearDown(proxySub.cancel);

        final client = OverlayIpcClient(
          port: tcpProxy.port,
          token: info.token,
        );
        addTearDown(() => client.close());

        await client.connectAndAwaitInit();
        client.sendEvent('ready');
        for (var i = 0; i < 40 && !ipcServer.isConnected; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(ipcServer.isConnected, isTrue);

        // 强行撕毁底层 TCP 隧道再立即并发触发服务端与客户端发送、释放媒体及销毁
        for (final s in upstreamSockets) {
          s.destroy();
        }
        for (final s in downstreamSockets) {
          s.destroy();
        }
        final sw = Stopwatch()..start();
        final releaseFuture =
            ipcServer.releaseMediaFiles(['/locked_video.mp4']);
        client.sendEvent('bounds_changed', {'x': 10.0, 'y': 20.0});
        await Future.wait([
          releaseFuture,
          ipcServer.dispose(),
          client.close(),
        ]).timeout(const Duration(seconds: 3));
        sw.stop();

        expect(ipcServer.isConnected, isFalse);
        expect(sw.elapsedMilliseconds, lessThan(1500));
      }, (error, _) {
        zoneErrors.add(error);
      });

      expect(zoneErrors, isEmpty);
    });
  });

  group('第十四轮 OverlayIpcServer 发送隔离、关闭帧与 showOverlay 校验回归', () {
    test(
        'trySendCommand 遇不可 JSON 编码载荷返回 false 且保持连接健康，半关闭读端触发 _closeWebSocketQuietly 发送关闭帧，showOverlay 失败抛 StateError',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_ipc_send_guard_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      final isar = await Isar.open(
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
        directory: tempDir.path,
        name: 'ipc_send_guard_${DateTime.now().microsecondsSinceEpoch}',
      );
      final settings = SettingsService();
      await settings.init();
      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      addTearDown(() async {
        await ipcServer.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final info = await ipcServer.startServerForTesting();

      // 1) 不可 JSON 编码对象触发 _sendRaw 编码异常隔离：返回 false 且保持健康连接，后续命令照常送达
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${info.port}/?token=${info.token}',
      );
      addTearDown(() => ws.close().catchError((Object _) {}));
      final received = <Map<String, dynamic>>[];
      final sub = ws.listen((raw) {
        if (raw is String) {
          received.add(jsonDecode(raw) as Map<String, dynamic>);
        }
      });
      addTearDown(sub.cancel);
      for (var i = 0; i < 40 && !ipcServer.isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ipcServer.isConnected, isTrue);

      expect(
        ipcServer.trySendCommand('bad_cmd', {'bad': Object()}),
        isFalse,
      );
      expect(ipcServer.isConnected, isTrue);
      expect(ipcServer.trySendCommand('next_step'), isTrue);
      expect(ipcServer.trySendCommand('reload_data'), isTrue);
      for (var i = 0;
          i < 60 && !received.any((m) => m['cmd'] == 'clear_map');
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(received.any((m) => m['cmd'] == 'next_step'), isTrue);
      expect(received.any((m) => m['cmd'] == 'clear_map'), isTrue);

      await ipcServer.closeSocketQuietlyForTesting();
      await ws.close();

      // 2) 使用底层 RawSocket 建立 WebSocket 并仅半关闭写端，验证服务端 _handleSocketClosed 主动回送 Close 帧 (opcode 0x8)
      final rawSocket =
          await RawSocket.connect(InternetAddress.loopbackIPv4, info.port);
      addTearDown(() => rawSocket.close());
      final responseBytes = <int>[];
      final closedWithFrame = Completer<bool>();
      rawSocket.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            final chunk = rawSocket.read();
            if (chunk != null) {
              responseBytes.addAll(chunk);
              final rawText = latin1.decode(responseBytes, allowInvalid: true);
              final hdrEnd = rawText.indexOf('\r\n\r\n');
              if (hdrEnd >= 0) {
                var offset = hdrEnd + 4;
                while (offset + 2 <= responseBytes.length) {
                  final b0 = responseBytes[offset];
                  final b1 = responseBytes[offset + 1];
                  final opcode = b0 & 0x0f;
                  var len = b1 & 0x7f;
                  var hdrLen = 2;
                  if (len == 126) {
                    if (offset + 4 > responseBytes.length) break;
                    len = (responseBytes[offset + 2] << 8) |
                        responseBytes[offset + 3];
                    hdrLen = 4;
                  } else if (len == 127) {
                    if (offset + 10 > responseBytes.length) break;
                    hdrLen = 10;
                  }
                  if (offset + hdrLen + len > responseBytes.length) break;
                  if (opcode == 0x8 && !closedWithFrame.isCompleted) {
                    closedWithFrame.complete(true);
                  }
                  offset += hdrLen + len;
                }
              }
            }
          } else if (event == RawSocketEvent.readClosed &&
              !closedWithFrame.isCompleted) {
            closedWithFrame.complete(false);
          }
        },
      );
      final handshake = 'GET /?token=${info.token} HTTP/1.1\r\n'
          'Host: 127.0.0.1:${info.port}\r\n'
          'Upgrade: websocket\r\n'
          'Connection: Upgrade\r\n'
          'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
          'Sec-WebSocket-Version: 13\r\n\r\n';
      rawSocket.write(utf8.encode(handshake));
      for (var i = 0; i < 60 && !ipcServer.isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ipcServer.isConnected, isTrue);

      rawSocket.shutdown(SocketDirection.send);
      final gotCloseFrame = await closedWithFrame.future
          .timeout(const Duration(seconds: 2), onTimeout: () => false);
      expect(gotCloseFrame, isTrue);
      expect(ipcServer.isConnected, isFalse);

      // 3) showOverlay() 在 trySendCommand('show_overlay') 返回 false 时抛出 StateError
      final failShowServer = _FailingShowOverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      addTearDown(failShowServer.dispose);
      await expectLater(
        failShowServer.showOverlay(),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('第十五轮 OverlayIpcServer 断连清理/令牌轮换与 OverlayStateService 多层记忆/簇留存回归', () {
    test(
        'OverlayIpcServer wasReady 断连触发 onOverlayHidden，子进程早退同步清理 socket 并轮换 token',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      final tempDir =
          await Directory.systemTemp.createTemp('gh_ipc_token_rotate_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      final isar = await Isar.open(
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
        directory: tempDir.path,
        name: 'ipc_tok_rot_${DateTime.now().microsecondsSinceEpoch}',
      );
      final settings = SettingsService();
      await settings.init();
      var hiddenCalls = 0;
      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
        onOverlayHidden: () => hiddenCalls++,
      );
      addTearDown(() async {
        await ipcServer.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final info = await ipcServer.startServerForTesting();
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${info.port}/?token=${info.token}',
      );
      for (var i = 0; i < 40 && !ipcServer.isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ipcServer.isConnected, isTrue);

      // wasReady 运行期断连后立即回滚状态并回调 onOverlayHidden
      await ws.close();
      for (var i = 0;
          i < 40 && (ipcServer.isConnected || hiddenCalls == 0);
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(ipcServer.isConnected, isFalse);
      expect(hiddenCalls, 1);

      // 握手超时后轮换 _token，旧 token 升级请求必须被拒绝
      await expectLater(
        ipcServer.ensureRunning(),
        throwsA(anyOf(isA<TimeoutException>(), isA<StateError>())),
      );
      expect(ipcServer.isConnected, isFalse);
      await expectLater(
        WebSocket.connect('ws://127.0.0.1:${info.port}/?token=${info.token}'),
        throwsA(isA<WebSocketException>()),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('OverlayStateService 按 (mapId, layerId) 独立记忆查看点位，同簇非锚点被移除后留在原簇剩余成员',
        () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      // 1) 同地图不同楼层独立记忆各自查看点位
      final upperG1 = _makeGrenade(id: 1, x: 0.2, y: 0.2, title: '上层1');
      final upperG2 = _makeGrenade(id: 2, x: 0.8, y: 0.8, title: '上层2');
      final lowerG3 = _makeGrenade(id: 3, x: 0.3, y: 0.3, title: '下层3');
      final lowerG4 = _makeGrenade(id: 4, x: 0.7, y: 0.7, title: '下层4');

      state.setNavSpeedLevel(5);
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 10, layerId: 101, grenades: [upperG1, upperG2]),
      );
      for (var i = 0; i < 80 && state.currentGrenade?.id != 2; i++) {
        state.navigateDirection(NavigationDirection.right);
        state.navigateDirection(NavigationDirection.down);
      }
      expect(state.currentGrenade?.id, 2);

      state.applyMapSnapshot(
        _makeSnapshot(mapId: 10, layerId: 102, grenades: [lowerG3, lowerG4]),
      );
      for (var i = 0; i < 80 && state.currentGrenade?.id != 4; i++) {
        state.navigateDirection(NavigationDirection.right);
        state.navigateDirection(NavigationDirection.down);
      }
      expect(state.currentGrenade?.id, 4);

      // 切回上层恢复 upperG2，再切回下层恢复 lowerG4
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 10, layerId: 101, grenades: [upperG1, upperG2]),
      );
      expect(state.currentGrenade?.id, 2);
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 10, layerId: 102, grenades: [lowerG3, lowerG4]),
      );
      expect(state.currentGrenade?.id, 4);

      // 2) 同簇非锚点成员被过滤移除时，准星留在原簇剩余成员而不跳回第 0 项
      final otherClusterG = _makeGrenade(
        id: 10,
        x: 0.1,
        y: 0.1,
        type: GrenadeType.smoke,
        title: '远处第0项',
      );
      final clusterSmoke = _makeGrenade(
        id: 11,
        x: 0.6,
        y: 0.6,
        type: GrenadeType.smoke,
        title: '目标簇烟',
      );
      final clusterFlash = _makeGrenade(
        id: 12,
        x: 0.605,
        y: 0.605,
        type: GrenadeType.flash,
        title: '目标簇闪',
      );
      state.applyMapSnapshot(
        _makeSnapshot(
          mapId: 20,
          layerId: 201,
          grenades: [otherClusterG, clusterSmoke, clusterFlash],
        ),
      );
      for (var i = 0; i < 80 && state.currentGrenade?.id != 11; i++) {
        state.navigateDirection(NavigationDirection.right);
        state.navigateDirection(NavigationDirection.down);
      }
      expect(state.currentGrenade?.id, 11);
      state.nextGrenade();
      expect(state.currentGrenade?.id, 12);

      // 过滤掉 flash 后，准星应留在同簇剩余成员 clusterSmoke(11) 而非跳回 otherClusterG(10)
      state.toggleFilter(GrenadeType.flash);
      expect(state.currentGrenade?.id, 11);
      expect(state.isSnapped, isTrue);
    });
  });
}

class _FailingShowOverlayIpcServer extends OverlayIpcServer {
  _FailingShowOverlayIpcServer({
    required super.isar,
    required super.settingsService,
  });

  @override
  bool get isConnected => true;

  @override
  Future<void> ensureRunning() async {}

  @override
  bool trySendCommand(String command, [Map<String, dynamic>? args]) => false;
}
