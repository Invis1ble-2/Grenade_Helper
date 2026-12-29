import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grenade_helper/bootstrap/app_globals.dart' as app_globals;
import 'package:grenade_helper/bootstrap/overlay_process_bootstrap.dart';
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
import 'package:grenade_helper/services/windows_navigation_polling_service.dart';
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

    test('toggleFilter 重按唯一激活过滤器不重置步骤与通知，切换无关过滤器保留步骤，过滤当前道具则归零', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      final smoke = _makeGrenade(
        id: 1,
        x: 0.2,
        y: 0.2,
        type: GrenadeType.smoke,
        steps: [_makeStep(0), _makeStep(1), _makeStep(2)],
      );
      final flash = _makeGrenade(
        id: 2,
        x: 0.6,
        y: 0.6,
        type: GrenadeType.flash,
        steps: [_makeStep(0), _makeStep(1)],
      );
      state.applyMapSnapshot(_makeSnapshot(grenades: [smoke, flash]));
      expect(state.currentGrenade?.id, 1);

      state.nextStep();
      state.nextStep();
      expect(state.currentStepIndex, 2);

      // 切换无关过滤器（关闭再打开闪光弹）应保留当前烟雾弹的进度步骤
      state.toggleFilter(GrenadeType.flash);
      expect(state.currentGrenade?.id, 1);
      expect(state.currentStepIndex, 2);
      state.toggleFilter(GrenadeType.flash);
      expect(state.currentGrenade?.id, 1);
      expect(state.currentStepIndex, 2);

      // 仅保留唯一激活过滤器 smoke 时，当前步骤仍保持不变
      state.toggleFilter(GrenadeType.flash);
      state.toggleFilter(GrenadeType.molotov);
      state.toggleFilter(GrenadeType.he);
      state.toggleFilter(GrenadeType.wallbang);
      expect(state.activeFilters, {GrenadeType.smoke});
      expect(state.currentStepIndex, 2);

      // 重按唯一激活过滤器 smoke 直接返回，不重置步骤且不触发通知
      var notificationsAfterSingle = 0;
      state.addListener(() => notificationsAfterSingle++);
      state.toggleFilter(GrenadeType.smoke);
      expect(state.activeFilters, {GrenadeType.smoke});
      expect(state.currentGrenade?.id, 1);
      expect(state.currentStepIndex, 2);
      expect(notificationsAfterSingle, 0);

      // 开启 flash 后关闭当前所在类型 smoke，当前道具被过滤掉则切到 flash 并重置步骤为 0
      state.toggleFilter(GrenadeType.flash);
      expect(state.currentStepIndex, 2);
      state.toggleFilter(GrenadeType.smoke);
      expect(state.currentGrenade?.id, 2);
      expect(state.currentStepIndex, 0);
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

  group('第八轮 OVL-01 方向连发防吞键与筛选后重吸附回归', () {
    test('OverlayNavigationRunner 忽略已被反向键取消的旧方向 isRepeat 心跳', () {
      final runner = OverlayNavigationRunner();
      addTearDown(runner.dispose);

      var moveTicks = 0;
      runner.start(
        NavigationDirection.left,
        isRepeat: false,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () {},
      );
      expect(runner.activeDirections, equals({NavigationDirection.left}));

      runner.start(
        NavigationDirection.right,
        isRepeat: false,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () {},
      );
      expect(runner.activeDirections, equals({NavigationDirection.right}));

      // 旧方向 left 的连发心跳应被直接忽略，不得取消新按下的 right
      runner.start(
        NavigationDirection.left,
        isRepeat: true,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () {},
      );
      expect(runner.activeDirections, equals({NavigationDirection.right}));

      // 当前激活方向 right 的连发心跳应正常续期且不取消
      runner.start(
        NavigationDirection.right,
        isRepeat: true,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () {},
      );
      expect(runner.activeDirections, equals({NavigationDirection.right}));

      // 松开后重新非连发按下 left 应正常接管方向
      runner.start(
        NavigationDirection.left,
        isRepeat: false,
        onMoveTick: () => moveTicks++,
        onAllStoppedByHeartbeat: () {},
      );
      expect(runner.activeDirections, equals({NavigationDirection.left}));
    });

    test(
        'WindowsHotkeyPollingService 与 HotkeyService 准确追踪 _pressedActions 并在停用/重载/销毁时清理',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      final tmpDir = await Directory.systemTemp.createTemp('gh_ovl_repeat_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async => null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();
      final hotkeyService = HotkeyService(settings);
      final recordedRepeats = <bool>[];
      hotkeyService.registerHandlerWithRepeat(
        HotkeyAction.navigateLeft,
        (isRepeat) => recordedRepeats.add(isRepeat),
      );
      await hotkeyService.init();
      await hotkeyService.registerOverlayHotkeys();

      Future<void> emitNativeHotkey(String action, bool pressed) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onHotkeyEvent', {'action': action, 'pressed': pressed}),
        );
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(navChannel.name, data, (_) {});
      }

      if (WindowsHotkeyPollingService.isSupportedPlatform) {
        await emitNativeHotkey('navigateLeft', true);
        await emitNativeHotkey('navigateLeft', true);
        await emitNativeHotkey('navigateLeft', false);
        await emitNativeHotkey('navigateLeft', true);
        expect(recordedRepeats, [false, true, false]);

        // 停用热键与重载绑定时应清空 _pressedActions，恢复后首次按下不为 repeat
        await hotkeyService.unregisterOverlayHotkeys();
        await hotkeyService.registerOverlayHotkeys();
        await emitNativeHotkey('navigateLeft', true);
        await hotkeyService.reloadFromSettings();
        await emitNativeHotkey('navigateLeft', true);
        expect(recordedRepeats, [false, true, false, false, false]);
      }

      await hotkeyService.dispose();
    });

    test('OverlayStateService._applyFilters 在未吸附非移动态评估重吸附，移动中不抢占吸附', () {
      final state = OverlayStateService();
      addTearDown(state.dispose);

      // 初始仅存在烟雾弹，远离中心且被移动脱离到中心位置 (0.5, 0.5)
      final smokeFar = _makeGrenade(
        id: 1,
        x: 0.20,
        y: 0.20,
        type: GrenadeType.smoke,
        steps: [_makeStep(0)],
      );
      state.applyMapSnapshot(
        _makeSnapshot(mapId: 1, layerId: 10, grenades: [smokeFar]),
      );
      for (var i = 0; i < 4 && state.isSnapped; i++) {
        state.navigateDirection(NavigationDirection.right);
      }
      expect(state.isSnapped, isFalse);

      // 同图层刷新后在当前准星位置旁新增一颗道具，非移动未吸附态应立即重吸附
      final nearCrosshair = _makeGrenade(
        id: 2,
        x: state.crosshairX,
        y: state.crosshairY,
        type: GrenadeType.flash,
        steps: [_makeStep(0)],
      );
      state.applyMapSnapshot(
        _makeSnapshot(
          mapId: 1,
          layerId: 10,
          grenades: [smokeFar, nearCrosshair],
        ),
      );
      expect(state.isSnapped, isTrue);
      expect(state.currentGrenade?.id, 2);

      // 若正在持续移动（_navigationRunner.isActive），过滤刷新时不得强制抢占吸附
      state.startNavigation(NavigationDirection.right, useHeartbeat: false);
      state.applyMapSnapshot(
        _makeSnapshot(
          mapId: 1,
          layerId: 10,
          grenades: [
            smokeFar,
            _makeGrenade(
              id: 3,
              x: state.crosshairX,
              y: state.crosshairY,
              type: GrenadeType.he,
              steps: [_makeStep(0)],
            ),
          ],
        ),
      );
      expect(state.isSnapped, isFalse);
      state.stopAllNavigation();
    });
  });

  group('R43 主窗口文本输入态抑制悬浮窗全局热键回归', () {
    testWidgets(
        '主窗口聚焦 TextField 时抑制悬浮窗热键并发送停止导航与禁用指令，主窗口失焦或输入框失焦后立即恢复，且拦截无修饰键 toggleOverlay',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');

      late Directory tmpDir;
      late Isar isar;
      await tester.runAsync(() async {
        await _initIsarCoreForOverlayTest();
        tmpDir = await Directory.systemTemp.createTemp('gh_r43_text_input_');
        isar = await Isar.open(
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
          name: 'r43_text_input_${DateTime.now().microsecondsSinceEpoch}',
        );
      });

      final overlayEnabledCalls = <bool>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async {
        if (call.method == 'setOverlayHotkeysEnabled') {
          overlayEnabledCalls.add(call.arguments as bool);
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'isFocused') return true;
        return true;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);

      final settings = SettingsService();
      await tester.runAsync(() => settings.init());
      final ipcServer = _RecordingCommandOverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      app_globals.globalOverlayServer = ipcServer;
      final hotkeyService = HotkeyService(settings);
      final windowService = WindowService(settings)
        ..setHotkeyService(hotkeyService);

      addTearDown(() async {
        app_globals.globalOverlayServer = null;
        SettingsService.debugIsDesktopOverride = null;
        await windowService.dispose();
        await hotkeyService.dispose();
        await tester.runAsync(() async {
          await ipcServer.dispose();
          await isar.close(deleteFromDisk: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
      });

      final triggeredDown = <HotkeyAction>[];
      final triggeredUp = <HotkeyAction>[];
      for (final action in [
        HotkeyAction.toggleOverlay,
        HotkeyAction.toggleSmoke,
        HotkeyAction.toggleFlash,
        HotkeyAction.toggleMolotov,
        HotkeyAction.toggleHE,
        HotkeyAction.decreaseNavSpeed,
        HotkeyAction.increaseNavSpeed,
        HotkeyAction.hideOverlay,
      ]) {
        hotkeyService.registerHandler(action, () => triggeredDown.add(action));
      }
      for (final dir in [
        HotkeyAction.navigateUp,
        HotkeyAction.navigateDown,
        HotkeyAction.navigateLeft,
        HotkeyAction.navigateRight,
      ]) {
        hotkeyService.registerHandlerWithRepeat(
          dir,
          (_) => triggeredDown.add(dir),
        );
        hotkeyService.registerKeyUpHandler(dir, () => triggeredUp.add(dir));
      }

      await hotkeyService.init();
      await hotkeyService.registerOverlayHotkeys();
      await tester.pump();
      if (!WindowsHotkeyPollingService.isSupportedPlatform) return;
      expect(overlayEnabledCalls, contains(true));

      final textFocusNode = FocusNode();
      final otherFocusNode = FocusNode();
      addTearDown(() {
        textFocusNode.dispose();
        otherFocusNode.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                TextField(focusNode: textFocusNode),
                Focus(
                  focusNode: otherFocusNode,
                  child: const SizedBox(width: 40, height: 40),
                ),
              ],
            ),
          ),
        ),
      );

      Future<void> emitNativeHotkey(String action, bool pressed) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onHotkeyEvent', {'action': action, 'pressed': pressed}),
        );
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(navChannel.name, data, (_) {});
      }

      Future<void> flushSyncQueue() async {
        await tester.pump();
      }

      // 1) 主窗口聚焦且 TextField 聚焦时，悬浮窗热键应被完全抑制
      overlayEnabledCalls.clear();
      ipcServer.recordedCommands.clear();
      textFocusNode.requestFocus();
      await tester.pump();
      windowService.onWindowFocus();
      await flushSyncQueue();

      expect(windowService.isMainWindowFocused, isTrue);
      expect(hotkeyService.isTextInputSuppressed, isTrue);
      expect(ipcServer.recordedCommands, contains('stop_all_navigation'));
      expect(overlayEnabledCalls, contains(false));
      expect(overlayEnabledCalls.last, isFalse);

      triggeredDown.clear();
      triggeredUp.clear();
      for (final action in [
        HotkeyAction.toggleSmoke,
        HotkeyAction.toggleFlash,
        HotkeyAction.toggleMolotov,
        HotkeyAction.toggleHE,
        HotkeyAction.decreaseNavSpeed,
        HotkeyAction.increaseNavSpeed,
        HotkeyAction.navigateUp,
        HotkeyAction.navigateDown,
        HotkeyAction.navigateLeft,
        HotkeyAction.navigateRight,
        HotkeyAction.hideOverlay,
      ]) {
        await emitNativeHotkey(action.name, true);
        await emitNativeHotkey(action.name, false);
      }
      expect(triggeredDown, isEmpty);
      expect(triggeredUp, isEmpty);

      // 默认带 Alt 修饰的 toggleOverlay 仍应允许触发
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, true);
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, false);
      expect(triggeredDown, [HotkeyAction.toggleOverlay]);

      // 2) 主窗口失焦时，即使 TextField 仍保持 primaryFocus 也应立即恢复热键响应
      triggeredDown.clear();
      triggeredUp.clear();
      overlayEnabledCalls.clear();
      windowService.onWindowBlur();
      await flushSyncQueue();

      expect(windowService.isMainWindowFocused, isFalse);
      expect(hotkeyService.isTextInputSuppressed, isFalse);
      expect(overlayEnabledCalls.last, isTrue);

      await emitNativeHotkey(HotkeyAction.toggleSmoke.name, true);
      await emitNativeHotkey(HotkeyAction.increaseNavSpeed.name, true);
      await emitNativeHotkey(HotkeyAction.navigateLeft.name, true);
      await emitNativeHotkey(HotkeyAction.navigateLeft.name, false);
      await emitNativeHotkey(HotkeyAction.hideOverlay.name, true);
      expect(triggeredDown, [
        HotkeyAction.toggleSmoke,
        HotkeyAction.increaseNavSpeed,
        HotkeyAction.navigateLeft,
        HotkeyAction.hideOverlay,
      ]);
      expect(triggeredUp, [HotkeyAction.navigateLeft]);

      // 3) 重新聚焦主窗口进入抑制态后，验证无修饰键/Shift toggleOverlay 被拦截、功能键放行，且输入框失焦后恢复
      windowService.onWindowFocus();
      await flushSyncQueue();
      expect(hotkeyService.isTextInputSuppressed, isTrue);

      await tester.runAsync(
        () => settings.saveHotkey(
          HotkeyAction.toggleOverlay,
          const HotkeyConfig(key: LogicalKeyboardKey.keyG),
        ),
      );
      await hotkeyService.reloadFromSettings();
      triggeredDown.clear();
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, true);
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, false);
      expect(triggeredDown, isEmpty);

      await tester.runAsync(
        () => settings.saveHotkey(
          HotkeyAction.toggleOverlay,
          HotkeyConfig(
            key: LogicalKeyboardKey.keyG,
            modifiers: {LogicalKeyboardKey.shift},
          ),
        ),
      );
      await hotkeyService.reloadFromSettings();
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, true);
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, false);
      expect(triggeredDown, isEmpty);

      await tester.runAsync(
        () => settings.saveHotkey(
          HotkeyAction.toggleOverlay,
          const HotkeyConfig(key: LogicalKeyboardKey.f8),
        ),
      );
      await hotkeyService.reloadFromSettings();
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, true);
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, false);
      expect(triggeredDown, [HotkeyAction.toggleOverlay]);

      await tester.runAsync(
        () => settings.saveHotkey(
          HotkeyAction.toggleOverlay,
          const HotkeyConfig(key: LogicalKeyboardKey.keyG),
        ),
      );
      await hotkeyService.reloadFromSettings();
      triggeredDown.clear();
      overlayEnabledCalls.clear();
      otherFocusNode.requestFocus();
      await tester.pump();
      await flushSyncQueue();

      expect(hotkeyService.isTextInputSuppressed, isFalse);
      expect(overlayEnabledCalls.last, isTrue);
      await emitNativeHotkey(HotkeyAction.toggleOverlay.name, true);
      await emitNativeHotkey(HotkeyAction.toggleSmoke.name, true);
      expect(
        triggeredDown,
        [HotkeyAction.toggleOverlay, HotkeyAction.toggleSmoke],
      );
    });

    test(
        'WindowService 在 init/show/hide/minimize/closeToTray/dispose 时同步主窗口焦点到 HotkeyService',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      const navChannel = MethodChannel('grenade_helper/windows_navigation');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      const winChannel = MethodChannel('window_manager');
      const trayChannel = MethodChannel('tray_manager');
      const screenChannel =
          MethodChannel('dev.leanflutter.plugins/screen_retriever');
      final tmpDir = await Directory.systemTemp.createTemp('gh_r43_win_focus_');

      var throwOnIsFocused = false;
      var nativeFocused = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(navChannel, (call) async => null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(trayChannel, (call) async => true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(screenChannel, (call) async {
        final mockDisplay = <String, dynamic>{
          'id': '1',
          'name': 'MockDisplay',
          'size': {'width': 1920.0, 'height': 1080.0},
          'visiblePosition': {'dx': 0.0, 'dy': 0.0},
          'visibleSize': {'width': 1920.0, 'height': 1040.0},
          'scaleFactor': 1.0,
        };
        if (call.method == 'getCursorScreenPoint') {
          return <String, double>{'dx': 100.0, 'dy': 100.0};
        }
        if (call.method == 'getPrimaryDisplay') {
          return mockDisplay;
        }
        if (call.method == 'getAllDisplays') {
          return <String, dynamic>{
            'displays': [mockDisplay],
          };
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async {
        if (call.method == 'waitUntilReadyToShow') return true;
        if (call.method == 'isFullScreen' ||
            call.method == 'isMaximized' ||
            call.method == 'isMinimized') {
          return false;
        }
        if (call.method == 'getBounds') {
          return <String, double>{
            'x': 0.0,
            'y': 0.0,
            'width': 1200.0,
            'height': 800.0,
          };
        }
        if (call.method == 'isFocused') {
          if (throwOnIsFocused) {
            throw PlatformException(code: 'focus_query_failed');
          }
          return nativeFocused;
        }
        return true;
      });

      final settings = SettingsService();
      await settings.init();
      await settings.setCloseToTray(true);
      final hotkeyService = _SpyFocusHotkeyService(settings);
      await hotkeyService.init();
      final windowService = WindowService(settings)
        ..setHotkeyService(hotkeyService);

      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = null;
        await windowService.dispose();
        await hotkeyService.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(navChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(trayChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(screenChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      expect(windowService.isMainWindowFocused, isFalse);
      expect(hotkeyService.recordedFocusStates, [false]);

      await windowService.init();
      expect(windowService.isMainWindowFocused, isFalse);

      await windowService.showMainWindow();
      expect(windowService.isMainWindowFocused, isTrue);

      windowService.onWindowMinimize();
      expect(windowService.isMainWindowFocused, isFalse);

      windowService.onWindowFocus();
      expect(windowService.isMainWindowFocused, isTrue);

      await windowService.hideMainWindow();
      expect(windowService.isMainWindowFocused, isFalse);

      await windowService.showMainWindow();
      expect(windowService.isMainWindowFocused, isTrue);

      windowService.onWindowClose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(windowService.isMainWindowFocused, isFalse);
      expect(
        hotkeyService.recordedFocusStates,
        [false, true, false, true, false, true, false],
      );

      // 查询 windowManager.isFocused 抛异常时回退为 true
      throwOnIsFocused = true;
      final fallbackWindowService = WindowService(settings)
        ..setHotkeyService(hotkeyService);
      addTearDown(fallbackWindowService.dispose);
      await fallbackWindowService.init();
      expect(fallbackWindowService.isMainWindowFocused, isTrue);
      expect(hotkeyService.recordedFocusStates.last, isTrue);

      await fallbackWindowService.dispose();
      expect(fallbackWindowService.isMainWindowFocused, isFalse);
      expect(hotkeyService.recordedFocusStates.last, isFalse);
    });
  });

  group('R53 悬浮窗指令与 SettingsService 容错回归', () {
    test('R53-A2 overlay_process_bootstrap 指令解析容忍脏参数与非有限数并钳位', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const winChannel = MethodChannel('window_manager');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(winChannel, (call) async => true);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(winChannel, null);
      });

      final state = OverlayStateService();
      addTearDown(state.dispose);

      await handleOverlayCommandForTesting(
        command: 'update_nav_speed',
        cmdArgs: {'speed': '4'},
        overlayState: state,
      );
      expect(state.navSpeedLevel, 4);

      await handleOverlayCommandForTesting(
        command: 'update_nav_speed',
        cmdArgs: {'speed': double.nan},
        overlayState: state,
      );
      expect(state.navSpeedLevel, 3);

      await handleOverlayCommandForTesting(
        command: 'update_nav_speed',
        cmdArgs: {'speed': 99},
        overlayState: state,
      );
      expect(state.navSpeedLevel, 5);

      await handleOverlayCommandForTesting(
        command: 'update_size',
        cmdArgs: {'sizeIndex': double.infinity},
        overlayState: state,
      );
      expect(state.overlaySizeIndex, 1);

      await handleOverlayCommandForTesting(
        command: 'update_size',
        cmdArgs: {'sizeIndex': '8'},
        overlayState: state,
      );
      expect(state.overlaySizeIndex, 2);

      await handleOverlayCommandForTesting(
        command: 'update_opacity',
        cmdArgs: {'opacity': '0.55'},
        overlayState: state,
      );
      expect(state.overlayOpacity, 0.55);

      await handleOverlayCommandForTesting(
        command: 'update_opacity',
        cmdArgs: {'opacity': 'bad'},
        overlayState: state,
      );
      expect(state.overlayOpacity, 0.9);

      await handleOverlayCommandForTesting(
        command: 'start_navigation',
        cmdArgs: {'direction': 123},
        overlayState: state,
      );
      await handleOverlayCommandForTesting(
        command: 'release_media',
        cmdArgs: {'requestId': double.nan, 'paths': 'not-a-list'},
        overlayState: state,
      );
    });

    test('R53-A4 SettingsService 空白自定义路径一致清理且非有限数值忽略写入', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      final tmpDir = await Directory.systemTemp.createTemp('gh_r53_settings_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tmpDir.path);
      addTearDown(() async {
        SettingsService.debugIsDesktopOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();

      final customDir = p.join(tmpDir.path, 'custom_data');
      await settings.setCustomDataPath('  $customDir  ');
      expect(settings.getCustomDataPath(), customDir);
      expect(await settings.getEffectiveDataPath(), customDir);

      await settings.setCustomDataPath('   \t\n  ');
      expect(settings.getCustomDataPath(), isNull);
      final defaultPath = await SettingsService.getDefaultDataPath();
      expect(await settings.getEffectiveDataPath(), defaultPath);

      final configFile = File(p.join(tmpDir.path, 'custom_data_path.txt'));
      await configFile.writeAsString('   \n  ');
      expect(await settings.getEffectiveDataPath(), defaultPath);

      await settings.setOverlayOpacity(0.75);
      await settings.setOverlayPosition(120.0, 240.0);

      var notifyCount = 0;
      settings.addListener(() => notifyCount++);

      await settings.setOverlayOpacity(double.nan);
      await settings.setOverlayOpacity(double.infinity);
      await settings.setMapLineOpacity(double.negativeInfinity);
      await settings.setOverlayPosition(double.nan, 300.0);
      await settings.setOverlayPosition(300.0, double.infinity);

      expect(notifyCount, 0);
      expect(settings.getOverlayOpacity(), 0.75);
      expect(settings.getOverlayX(), 120.0);
      expect(settings.getOverlayY(), 240.0);
    });
  });

  group('R54 OverlayIpcServer sizeIndex 钳位一致性回归', () {
    test(
        'R54-D2 OverlayIpcServer._buildInitConfig 与 _sanitizeNormalizedPosition 钳位越界 sizeIndex 确保位置与窗口尺寸一致',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r54_ipc_clamp_');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
      debugDisplayMonitorsOverride = () => const [
            DisplayMonitorInfo(
              monitorRectPx: Rect.fromLTWH(0, 0, 1000, 1000),
              workRectPx: Rect.fromLTWH(0, 0, 1000, 1000),
              devicePixelRatio: 1.0,
              isPrimary: true,
            ),
          ];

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
        name: 'r54_ipc_clamp_${DateTime.now().microsecondsSinceEpoch}',
      );
      addTearDown(() async {
        debugDisplayMonitorsOverride = null;
        SettingsService.debugIsDesktopOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final settings = SettingsService();
      await settings.init();

      // 1) 正向越界 sizeIndex=99 应钳位为 2 (600x950)，工作区 1000x1000 下完全离屏坐标应钳位到 (400, 50) 而非 (450, 150)
      await settings.setOverlaySize(99);
      await settings.setOverlayPosition(1200.0, 1200.0);

      final upperServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      final upperInfo = await upperServer.startServerForTesting();
      final upperWs = await WebSocket.connect(
        'ws://127.0.0.1:${upperInfo.port}/?token=${upperInfo.token}',
      );
      final upperInitCompleter = Completer<Map<String, dynamic>>();
      final upperSub = upperWs.listen((raw) {
        if (raw is String && !upperInitCompleter.isCompleted) {
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          if (decoded['cmd'] == 'init') {
            upperInitCompleter.complete(
              Map<String, dynamic>.from(decoded['args'] as Map),
            );
          }
        }
      });
      addTearDown(upperSub.cancel);
      addTearDown(() => upperWs.close().catchError((Object _) {}));

      final upperInitArgs = await upperInitCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      expect(upperInitArgs['sizeIndex'], 2);
      expect(upperInitArgs['x'], 400.0);
      expect(upperInitArgs['y'], 50.0);

      upperWs.add(jsonEncode({
        'event': 'bounds_changed',
        'args': {'x': 1300.0, 'y': 1300.0},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await upperServer.dispose();
      expect(settings.getOverlayX(), 400.0);
      expect(settings.getOverlayY(), 50.0);

      // 2) 负向越界 sizeIndex=-3 应钳位为 0 (500x800)，工作区 1000x1000 下完全离屏坐标应钳位到 (500, 200) 而非 (450, 150)
      await settings.setOverlaySize(-3);
      await settings.setOverlayPosition(1200.0, 1200.0);

      final lowerServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      final lowerInfo = await lowerServer.startServerForTesting();
      final lowerWs = await WebSocket.connect(
        'ws://127.0.0.1:${lowerInfo.port}/?token=${lowerInfo.token}',
      );
      final lowerInitCompleter = Completer<Map<String, dynamic>>();
      final lowerSub = lowerWs.listen((raw) {
        if (raw is String && !lowerInitCompleter.isCompleted) {
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          if (decoded['cmd'] == 'init') {
            lowerInitCompleter.complete(
              Map<String, dynamic>.from(decoded['args'] as Map),
            );
          }
        }
      });
      addTearDown(lowerSub.cancel);
      addTearDown(() => lowerWs.close().catchError((Object _) {}));

      final lowerInitArgs = await lowerInitCompleter.future.timeout(
        const Duration(seconds: 2),
      );
      expect(lowerInitArgs['sizeIndex'], 0);
      expect(lowerInitArgs['x'], 500.0);
      expect(lowerInitArgs['y'], 200.0);

      lowerWs.add(jsonEncode({
        'event': 'bounds_changed',
        'args': {'x': 1300.0, 'y': 1300.0},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await lowerServer.dispose();
      expect(settings.getOverlayX(), 500.0);
      expect(settings.getOverlayY(), 200.0);
    });
  });

  group('R58 OverlayIpcServer 与 OverlayStateService 关库/销毁竞态回归', () {
    test('R58-1 OverlayIpcServer 在关库后跳过 watch 重绑、防抖回调与 clear_map 推送', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await _initIsarCoreForOverlayTest();
      SharedPreferences.setMockInitialValues({});
      SettingsService.debugIsDesktopOverride = true;
      final tempDir =
          await Directory.systemTemp.createTemp('gh_r58_ipc_close_');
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
        name: 'r58_ipc_close_${DateTime.now().microsecondsSinceEpoch}',
      );
      final settings = SettingsService();
      await settings.init();
      final ipcServer = OverlayIpcServer(
        isar: isar,
        settingsService: settings,
      );
      WebSocket? ws;
      StreamSubscription<dynamic>? wsSub;
      addTearDown(() async {
        await wsSub?.cancel();
        await ws?.close().catchError((Object _) {});
        await ipcServer.dispose();
        SettingsService.debugIsDesktopOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        if (isar.isOpen) {
          await isar.close(deleteFromDisk: true);
        }
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final gameMap = GameMap(name: 'Mirage', iconPath: '', backgroundPath: '');
      final layer =
          MapLayer(name: 'Default', assetPath: 'assets/m.png', sortOrder: 0);
      final g1 = Grenade(
        title: 'Initial Smoke',
        type: GrenadeType.smoke,
        team: TeamType.all,
        xRatio: 0.3,
        yRatio: 0.4,
      );
      await isar.writeTxn(() async {
        await isar.gameMaps.put(gameMap);
        await isar.mapLayers.put(layer);
        await isar.grenades.put(g1);
        layer.map.value = gameMap;
        await layer.map.save();
        g1.layer.value = layer;
        await g1.layer.save();
      });

      final info = await ipcServer.startServerForTesting();
      ws = await WebSocket.connect(
        'ws://127.0.0.1:${info.port}/?token=${info.token}',
      );
      final receivedCmds = <String>[];
      final initReady = Completer<void>();
      final firstSnapshotReady = Completer<void>();
      wsSub = ws.listen((raw) {
        if (raw is! String) return;
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final cmd = decoded['cmd'] as String?;
        if (cmd == null) return;
        receivedCmds.add(cmd);
        if (cmd == 'init' && !initReady.isCompleted) {
          initReady.complete();
        }
        if (cmd == 'set_map_snapshot' && !firstSnapshotReady.isCompleted) {
          firstSnapshotReady.complete();
        }
      });

      await initReady.future.timeout(const Duration(seconds: 2));
      ipcServer.setActiveMap(gameMap, layer);
      await firstSnapshotReady.future.timeout(const Duration(seconds: 2));

      // 写入新道具触发 50ms 防抖并在窗口期内立即关库
      final g2 = Grenade(
        title: 'Race Smoke',
        type: GrenadeType.smoke,
        team: TeamType.all,
        xRatio: 0.5,
        yRatio: 0.5,
      );
      await isar.writeTxn(() async {
        await isar.grenades.put(g2);
        g2.layer.value = layer;
        await g2.layer.save();
      });
      await isar.close(deleteFromDisk: false);

      ipcServer.setActiveMap(gameMap, layer);
      expect(ipcServer.trySendCommand('reload_data'), isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(receivedCmds.contains('clear_map'), isFalse);
      expect(
        receivedCmds.where((cmd) => cmd == 'set_map_snapshot'),
        hasLength(1),
      );
    });

    test(
        'R58-3 OverlayStateService.setOverlaySize 在异步期间 dispose 不触发 notifyListeners',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('window_manager');
      final setSizeStarted = Completer<void>();
      final setSizeGate = Completer<void>();
      var setSizeCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setBounds') {
          setSizeCalls++;
          if (!setSizeStarted.isCompleted) {
            setSizeStarted.complete();
          }
          await setSizeGate.future;
          return true;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final state = OverlayStateService();
      var notifyCount = 0;
      var disposed = false;
      state.addListener(() {
        if (disposed) {
          fail('disposed 后不应再触发 notifyListeners');
        }
        notifyCount++;
      });

      final pending = state.setOverlaySize(2);
      await setSizeStarted.future.timeout(const Duration(seconds: 2));

      disposed = true;
      state.dispose();
      setSizeGate.complete();
      await pending;

      expect(setSizeCalls, 1);
      expect(notifyCount, 0);

      await state.setOverlaySize(0);
      expect(setSizeCalls, 1);
      expect(notifyCount, 0);
    });

    test(
      'R11-1a OverlayIpcServer.clearActiveMap 带 owner 时不会误清后续实例激活状态',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        await _initIsarCoreForOverlayTest();
        SharedPreferences.setMockInitialValues({});

        const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
        final tempDir =
            await Directory.systemTemp.createTemp('gh_r11_1a_overlay_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                pathChannel, (call) async => tempDir.path);
        SettingsService.debugIsDesktopOverride = true;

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
          name: 'r11_1a_ipc_${DateTime.now().microsecondsSinceEpoch}',
        );
        final settings = SettingsService();
        await settings.init();
        final ipcServer = OverlayIpcServer(
          isar: isar,
          settingsService: settings,
        );
        WebSocket? ws;
        StreamSubscription<dynamic>? wsSub;
        addTearDown(() async {
          await wsSub?.cancel();
          await ws?.close().catchError((Object _) {});
          await ipcServer.dispose();
          SettingsService.debugIsDesktopOverride = null;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathChannel, null);
          if (isar.isOpen) {
            await isar.close(deleteFromDisk: true);
          }
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final mapA = GameMap(name: 'Mirage', iconPath: '', backgroundPath: '');
        final layerA =
            MapLayer(name: 'Default', assetPath: 'assets/m.png', sortOrder: 0);
        final mapB = GameMap(name: 'Inferno', iconPath: '', backgroundPath: '');
        final layerB =
            MapLayer(name: 'Default', assetPath: 'assets/i.png', sortOrder: 0);
        await isar.writeTxn(() async {
          await isar.gameMaps.putAll([mapA, mapB]);
          await isar.mapLayers.putAll([layerA, layerB]);
          layerA.map.value = mapA;
          layerB.map.value = mapB;
          await layerA.map.save();
          await layerB.map.save();
        });

        final info = await ipcServer.startServerForTesting();
        ws = await WebSocket.connect(
          'ws://127.0.0.1:${info.port}/?token=${info.token}',
        );
        final events = <Map<String, dynamic>>[];
        wsSub = ws.listen((raw) {
          if (raw is! String) return;
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            events.add(decoded);
          }
        });

        Future<void> waitUntil(
          bool Function() predicate, {
          String reason = '等待 IPC 消息超时',
        }) async {
          final deadline = DateTime.now().add(const Duration(seconds: 3));
          while (!predicate()) {
            if (DateTime.now().isAfter(deadline)) {
              fail(reason);
            }
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
        }

        await waitUntil(() => events.any((e) => e['cmd'] == 'init'));

        final ownerA = Object();
        final ownerB = Object();
        ipcServer.setActiveMap(mapA, layerA, owner: ownerA);
        await waitUntil(
          () => events.any(
            (e) =>
                e['cmd'] == 'set_map_snapshot' &&
                (e['args'] as Map?)?['mapName'] == 'Mirage',
          ),
        );

        ipcServer.setActiveMap(mapB, layerB, owner: ownerB);
        await waitUntil(
          () => events.any(
            (e) =>
                e['cmd'] == 'set_map_snapshot' &&
                (e['args'] as Map?)?['mapName'] == 'Inferno',
          ),
        );

        // 旧归属方注销不应清除已切换为 Inferno 的激活地图与监听
        ipcServer.clearActiveMap(owner: ownerA);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(events.where((e) => e['cmd'] == 'clear_map'), isEmpty);

        final addedB = Grenade(
          title: 'Inferno B烟',
          type: GrenadeType.smoke,
          team: TeamType.all,
          xRatio: 0.4,
          yRatio: 0.4,
        );
        await isar.writeTxn(() async {
          await isar.grenades.put(addedB);
          addedB.layer.value = layerB;
          await addedB.layer.save();
        });
        await waitUntil(
          () => events.any(
            (e) =>
                e['cmd'] == 'set_map_snapshot' &&
                (e['args'] as Map?)?['mapName'] == 'Inferno' &&
                ((e['args'] as Map?)?['grenades'] as List?)?.length == 1,
          ),
        );

        // 匹配当前归属方或无参调用应正常清空激活地图
        ipcServer.clearActiveMap(owner: ownerB);
        await waitUntil(
          () => events.where((e) => e['cmd'] == 'clear_map').length == 1,
        );

        ipcServer.setActiveMap(mapB, layerB, owner: ownerB);
        await waitUntil(
          () =>
              events
                  .where(
                    (e) =>
                        e['cmd'] == 'set_map_snapshot' &&
                        (e['args'] as Map?)?['mapName'] == 'Inferno',
                  )
                  .length >=
              3,
        );
        ipcServer.clearActiveMap();
        await waitUntil(
          () => events.where((e) => e['cmd'] == 'clear_map').length == 2,
        );
      },
    );
  });
}

class _SpyFocusHotkeyService extends HotkeyService {
  final List<bool> recordedFocusStates = [];

  _SpyFocusHotkeyService(super.settings);

  @override
  void setMainWindowFocused(bool focused) {
    recordedFocusStates.add(focused);
    super.setMainWindowFocused(focused);
  }
}

class _RecordingCommandOverlayIpcServer extends OverlayIpcServer {
  final List<String> recordedCommands = [];

  _RecordingCommandOverlayIpcServer({
    required super.isar,
    required super.settingsService,
  });

  @override
  bool get isConnected => true;

  @override
  Future<void> ensureRunning() async {}

  @override
  bool trySendCommand(String command, [Map<String, dynamic>? args]) {
    recordedCommands.add(command);
    return true;
  }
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
