import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:window_manager/window_manager.dart';

import '../models.dart';
import '../models/overlay_snapshot.dart';
import 'grenade_cluster_service.dart';
import 'overlay/overlay_navigation_geometry.dart';
import 'overlay/overlay_navigation_runner.dart';
import 'overlay/overlay_snap_coordinator.dart';
import 'settings_service.dart';

export 'overlay/overlay_navigation_geometry.dart' show NavigationDirection;

// 管理悬浮窗地图快照、类型筛选、道具步骤切换与方向导航状态
class OverlayStateService extends ChangeNotifier {
  OverlayMapSnapshot? _snapshot;
  List<OverlayGrenadeItem> _allGrenades = const [];
  List<OverlayGrenadeItem> _filteredGrenades = const [];
  List<GrenadeCluster> _clusters = const [];

  int _currentGrenadeIndex = 0;
  int _currentStepIndex = 0;

  final Set<int> _activeFilters = {
    GrenadeType.smoke,
    GrenadeType.flash,
    GrenadeType.molotov,
    GrenadeType.he,
    GrenadeType.wallbang,
  };

  final OverlaySnapCoordinator _snapCoordinator = OverlaySnapCoordinator();
  final OverlayNavigationRunner _navigationRunner = OverlayNavigationRunner();
  final Map<(int, int), int> _lastViewedGrenadeByLayer = {};

  int _navSpeedLevel = 3;
  bool _navigationLocked = false;
  bool _isFullscreenPreviewActive = false;
  bool _disposed = false;
  double _overlayOpacity = 0.9;
  int _overlaySizeIndex = 1;
  bool _showUpperFloorOnLower = false;
  VoidCallback? _videoTogglePlayPauseCallback;

  int get navSpeedLevel => _navSpeedLevel;
  bool get navigationLocked => _navigationLocked;
  bool get isFullscreenPreviewActive => _isFullscreenPreviewActive;
  Set<NavigationDirection> get activeNavigationDirections =>
      Set<NavigationDirection>.unmodifiable(_navigationRunner.activeDirections);
  double get overlayOpacity => _overlayOpacity;
  int get overlaySizeIndex => _overlaySizeIndex;
  bool get showUpperFloorOnLower => _showUpperFloorOnLower;

  String? get mapName => _snapshot?.mapName;
  String? get layerAssetPath => _snapshot?.layerAssetPath;
  String? get upperLayerAssetPath =>
      _showUpperFloorOnLower ? _snapshot?.upperLayerAssetPath : null;
  List<OverlayGrenadeItem> get filteredGrenades => _filteredGrenades;
  List<OverlayGrenadeItem> get allGrenades => _allGrenades;
  int get currentGrenadeIndex => _currentGrenadeIndex;
  int get currentStepIndex => _currentStepIndex;
  Set<int> get activeFilters => _activeFilters;

  double get crosshairX => _snapCoordinator.crosshairX;
  double get crosshairY => _snapCoordinator.crosshairY;
  bool get isSnapped => _snapCoordinator.isSnapped;
  bool get isSnapConfirmed => _snapCoordinator.isSnapConfirmed;

  bool get hasMap => _snapshot != null;

  OverlayGrenadeItem? get currentGrenade {
    if (_filteredGrenades.isEmpty ||
        _currentGrenadeIndex < 0 ||
        _currentGrenadeIndex >= _filteredGrenades.length) {
      return null;
    }
    return _filteredGrenades[_currentGrenadeIndex];
  }

  List<OverlayGrenadeItem> get currentClusterGrenades {
    final cluster = GrenadeClusterService.findClusterForGrenade(
      _clusters,
      currentGrenade,
    );
    return cluster?.members ?? const [];
  }

  int get currentClusterIndex {
    final cluster = currentClusterGrenades;
    if (cluster.isEmpty || currentGrenade == null) return 0;
    return cluster.indexWhere((g) => g.id == currentGrenade!.id);
  }

  double get _moveSpeed =>
      OverlayNavigationGeometry.speedForLevel(_navSpeedLevel);
  double get _snapThreshold =>
      OverlayNavigationGeometry.snapThresholdForLevel(_navSpeedLevel);

  void setNavigationLocked(bool locked) {
    if (_navigationLocked == locked) return;
    _navigationLocked = locked;
    if (locked) {
      stopAllNavigation();
    } else {
      notifyListeners();
    }
  }

  void setNavSpeedLevel(int level) {
    final next = level.clamp(1, 5);
    if (_navSpeedLevel == next) return;
    _navSpeedLevel = next;
    notifyListeners();
  }

  void increaseNavSpeed() {
    if (_navSpeedLevel < 5) {
      setNavSpeedLevel(_navSpeedLevel + 1);
    }
  }

  void decreaseNavSpeed() {
    if (_navSpeedLevel > 1) {
      setNavSpeedLevel(_navSpeedLevel - 1);
    }
  }

  void setVideoTogglePlayPauseCallback(VoidCallback? callback) {
    _videoTogglePlayPauseCallback = callback;
  }

  void triggerVideoTogglePlayPause() {
    _videoTogglePlayPauseCallback?.call();
  }

  void refresh() {
    notifyListeners();
  }

  void setFullscreenPreviewActive(bool active) {
    _isFullscreenPreviewActive = active;
  }

  static double normalizeOpacity(double value) =>
      normalizeOverlayOpacity(value);

  void setOpacity(double value) {
    _overlayOpacity = normalizeOpacity(value);
    notifyListeners();
  }

  void setShowUpperFloorOnLower(bool value) {
    if (_showUpperFloorOnLower == value) return;
    _showUpperFloorOnLower = value;
    notifyListeners();
  }

  void initOverlaySizeIndex(int sizeIndex) {
    _overlaySizeIndex = sizeIndex;
  }

  Future<void> setOverlaySize(int index) async {
    if (_disposed) return;
    _overlaySizeIndex = index;
    if (_isFullscreenPreviewActive) {
      notifyListeners();
      return;
    }
    final s = SettingsService.calculateSizePixels(index);
    try {
      await windowManager.setSize(Size(s.$1, s.$2));
    } catch (e) {
      debugPrint('[OverlayStateService] Error resizing window: $e');
    }
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _navigationRunner.dispose();
    _snapCoordinator.dispose();
    super.dispose();
  }

  void applyMapSnapshot(OverlayMapSnapshot snapshot) {
    final sameLayer = _snapshot != null &&
        _snapshot!.mapId == snapshot.mapId &&
        _snapshot!.layerId == snapshot.layerId;

    if (sameLayer) {
      final wasEmpty = _filteredGrenades.isEmpty;
      _snapshot = snapshot;
      _allGrenades = snapshot.grenades;
      _applyFilters(preserveStep: true);
      if (wasEmpty && _filteredGrenades.isNotEmpty) {
        _snapCoordinator.initForGrenade(_clusters, currentGrenade);
      }
      notifyListeners();
      return;
    }

    _rememberCurrentGrenadeForLayer();
    _snapshot = snapshot;
    _allGrenades = snapshot.grenades;
    _applyFilters();

    final lastGrenadeId =
        _lastViewedGrenadeByLayer[(snapshot.mapId, snapshot.layerId)];
    if (lastGrenadeId != null) {
      final idx = _filteredGrenades.indexWhere((g) => g.id == lastGrenadeId);
      _currentGrenadeIndex = idx >= 0 ? idx : 0;
    } else {
      _currentGrenadeIndex = 0;
    }
    _currentStepIndex = 0;
    _snapCoordinator.initForGrenade(_clusters, currentGrenade);
    notifyListeners();
  }

  void clearMap() {
    _rememberCurrentGrenadeForLayer();
    _snapshot = null;
    _allGrenades = const [];
    _filteredGrenades = const [];
    _clusters = const [];
    _currentGrenadeIndex = 0;
    _currentStepIndex = 0;
    _snapCoordinator.clearAllForMapClear();
    notifyListeners();
  }

  void toggleFilter(int type) {
    if (_activeFilters.contains(type)) {
      if (_activeFilters.length <= 1) {
        return;
      }
      _activeFilters.remove(type);
    } else {
      _activeFilters.add(type);
    }
    _applyFilters(preserveStep: true);
    notifyListeners();
  }

  void prevGrenade() => _shiftClusterGrenade(-1);

  void nextGrenade() => _shiftClusterGrenade(1);

  void prevStep() => _shiftStepIndex(-1);

  void nextStep() => _shiftStepIndex(1);

  void startNavigation(
    NavigationDirection direction, {
    bool useHeartbeat = true,
    bool isRepeat = false,
  }) {
    if (_navigationLocked) return;
    _navigationRunner.start(
      direction,
      useHeartbeat: useHeartbeat,
      isRepeat: isRepeat,
      onMoveTick: _updateCrosshairPosition,
      onAllStoppedByHeartbeat: _finishNavigationAndNotify,
    );
  }

  void stopNavigation(NavigationDirection direction) {
    _navigationRunner.stop(
      direction,
      onAllStopped: _finishNavigationAndNotify,
    );
  }

  void stopAllNavigation() {
    _navigationRunner.stopAll(onStopped: _finishNavigationAndNotify);
  }

  void navigateDirection(NavigationDirection direction) {
    if (_navigationLocked) return;
    _recordNavigationActivity();

    final wasSnapped = _snapCoordinator.isSnapped;
    final delta = OverlayNavigationGeometry.computeStepDelta(
      direction,
      _moveSpeed,
      _snapThreshold,
      isSnapped: wasSnapped,
    );
    _releaseSnapForMoveIfNeeded();
    _snapCoordinator.moveBy(delta.dx, delta.dy);

    _evaluateSnap(ignoreCurrent: false);
    notifyListeners();
  }

  void setGrenadeIndex(int index) {
    if (index >= 0 && index < _filteredGrenades.length) {
      _currentGrenadeIndex = index;
      _currentStepIndex = 0;
      _snapCoordinator.initForGrenade(_clusters, currentGrenade);
      notifyListeners();
    }
  }

  void _rememberCurrentGrenadeForLayer() {
    if (_snapshot != null && currentGrenade != null) {
      _lastViewedGrenadeByLayer[(_snapshot!.mapId, _snapshot!.layerId)] =
          currentGrenade!.id;
    }
  }

  void _applyFilters({bool preserveStep = false}) {
    final wasSnapped = _snapCoordinator.isSnapped;
    final wasEmpty = _filteredGrenades.isEmpty;
    final currentGrenadeId = currentGrenade?.id;
    final prevClusterIds = currentClusterGrenades.map((g) => g.id).toSet();
    final previousStepIndex = _currentStepIndex;

    _filteredGrenades = GrenadeClusterService.sortGrenades(
      _allGrenades.where((g) => _activeFilters.contains(g.type)),
    );
    _clusters = GrenadeClusterService.buildClusters(
      _filteredGrenades,
      threshold: OverlayNavigationGeometry.clusterThreshold,
    );

    if (_filteredGrenades.isEmpty) {
      _currentGrenadeIndex = 0;
      _currentStepIndex = 0;
      _snapCoordinator.reset();
      return;
    }

    final idx = currentGrenadeId == null
        ? -1
        : _filteredGrenades.indexWhere((g) => g.id == currentGrenadeId);
    final previousGrenadeFound = currentGrenadeId != null && idx >= 0;
    var fallbackClusterMemberFound = false;
    if (previousGrenadeFound) {
      _currentGrenadeIndex = idx;
    } else {
      final clusterIdx = prevClusterIds.isEmpty
          ? -1
          : _filteredGrenades.indexWhere((g) => prevClusterIds.contains(g.id));
      if (clusterIdx >= 0) {
        _currentGrenadeIndex = clusterIdx;
        fallbackClusterMemberFound = true;
      } else {
        _currentGrenadeIndex = 0;
      }
    }

    if (preserveStep && previousGrenadeFound) {
      final stepCount = _filteredGrenades[idx].steps.length;
      _currentStepIndex =
          stepCount > 0 ? previousStepIndex.clamp(0, stepCount - 1) : 0;
    } else {
      _currentStepIndex = 0;
    }

    if (!previousGrenadeFound &&
        !fallbackClusterMemberFound &&
        currentGrenade != null &&
        (wasSnapped || wasEmpty)) {
      _snapCoordinator.initForGrenade(_clusters, currentGrenade);
    } else if (previousGrenadeFound ||
        fallbackClusterMemberFound ||
        currentGrenade != null) {
      _snapCoordinator.syncWithClusters(
        _clusters,
        currentGrenade,
        onSnapConfirmed: notifyListeners,
      );
    }
    if (!_snapCoordinator.isSnapped && !_navigationRunner.isActive) {
      _evaluateSnap(ignoreCurrent: false);
    }
  }

  void _shiftClusterGrenade(int delta) {
    final cluster = currentClusterGrenades;
    if (cluster.length <= 1) return;

    final targetClusterIdx = currentClusterIndex + delta;
    if (targetClusterIdx < 0 || targetClusterIdx >= cluster.length) return;

    final targetGrenade = cluster[targetClusterIdx];
    final globalIdx =
        _filteredGrenades.indexWhere((g) => g.id == targetGrenade.id);
    if (globalIdx >= 0 && globalIdx != _currentGrenadeIndex) {
      _currentGrenadeIndex = globalIdx;
      _currentStepIndex = 0;
      notifyListeners();
    }
  }

  void _shiftStepIndex(int delta) {
    final grenade = currentGrenade;
    if (grenade == null || grenade.steps.isEmpty) return;
    final count = grenade.steps.length;
    _currentStepIndex = (_currentStepIndex + delta + count) % count;
    notifyListeners();
  }

  void _updateCrosshairPosition() {
    if (!_navigationRunner.isActive) return;
    _recordNavigationActivity();

    final delta = OverlayNavigationGeometry.computeContinuousDelta(
      _navigationRunner.activeDirections,
      _moveSpeed,
      isSnapped: _snapCoordinator.isSnapped,
    );
    _releaseSnapForMoveIfNeeded();
    _snapCoordinator.moveBy(delta.dx, delta.dy);

    _evaluateSnap(ignoreCurrent: false);
    notifyListeners();
  }

  void _finishNavigationAndNotify() {
    _evaluateSnap(ignoreCurrent: false);
    notifyListeners();
  }

  void _recordNavigationActivity() {
    _snapCoordinator.recordNavigationActivity(
      hasActiveNavigation: () => _navigationRunner.isActive,
      onResnapReady: _finishNavigationAndNotify,
    );
  }

  void _releaseSnapForMoveIfNeeded() {
    _snapCoordinator.releaseSnapForMove(
      clusters: _clusters,
      currentGrenade: currentGrenade,
      hasActiveNavigation: () => _navigationRunner.isActive,
      onResnapReady: _finishNavigationAndNotify,
    );
  }

  void _evaluateSnap({required bool ignoreCurrent}) {
    if (_filteredGrenades.isEmpty || _clusters.isEmpty) {
      _snapCoordinator.reset();
      return;
    }
    _snapCoordinator.evaluateSnap(
      clusters: _clusters,
      currentGrenade: currentGrenade,
      snapThreshold: _snapThreshold,
      isMoving: _navigationRunner.isActive,
      ignoreCurrent: ignoreCurrent,
      onSelectGrenade: (targetGrenade) {
        final previousIndex = _currentGrenadeIndex;
        final globalIdx = _filteredGrenades
            .indexWhere((grenade) => grenade.id == targetGrenade.id);
        if (globalIdx >= 0) {
          _currentGrenadeIndex = globalIdx;
          if (globalIdx != previousIndex) {
            _currentStepIndex = 0;
          }
        }
      },
      onSnapConfirmed: notifyListeners,
    );
  }
}
