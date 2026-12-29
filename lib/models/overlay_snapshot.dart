import 'package:flutter/foundation.dart';

import '../models.dart';
import '../services/settings/hotkey_models.dart'
    show decodeHotkeyBindings, encodeHotkeyBindings;
import '../services/settings_service.dart';

double normalizeOverlayOpacity(double value) =>
    value.isFinite ? value.clamp(0.3, 1.0) : 0.9;

double? _tryReadFiniteDouble(Object? raw) {
  if (raw is num) return raw.isFinite ? raw.toDouble() : null;
  if (raw is String) {
    final parsed = double.tryParse(raw.trim());
    return (parsed != null && parsed.isFinite) ? parsed : null;
  }
  return null;
}

double readOverlayFiniteDouble(Object? raw, double fallback) =>
    _tryReadFiniteDouble(raw) ?? fallback;

int? tryReadOverlayInt(Object? raw, {bool round = false}) {
  if (raw is int) return raw;
  if (raw is num) {
    if (!raw.isFinite) return null;
    return round ? raw.round() : raw.toInt();
  }
  if (raw is String) {
    final trimmed = raw.trim();
    final parsedInt = int.tryParse(trimmed);
    if (parsedInt != null) return parsedInt;
    final parsedDouble = double.tryParse(trimmed);
    if (parsedDouble != null && parsedDouble.isFinite) {
      return round ? parsedDouble.round() : parsedDouble.toInt();
    }
  }
  return null;
}

int _readInt(Object? raw, int fallback) => tryReadOverlayInt(raw) ?? fallback;

String _readString(Object? raw, [String fallback = '']) =>
    raw is String ? raw : fallback;

bool _readBool(Object? raw, [bool fallback = false]) =>
    raw is bool ? raw : fallback;

Map<String, dynamic>? _asStringKeyMap(Object? raw) {
  if (raw is! Map) return null;
  if (raw is Map<String, dynamic>) return raw;
  return <String, dynamic>{
    for (final entry in raw.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

bool _isUnsetThrowPlaceholder(Grenade grenade) =>
    grenade.type != GrenadeType.wallbang &&
    hasValidImpactPoint(grenade) &&
    isZeroLengthPointPair(
      grenade.xRatio,
      grenade.yRatio,
      grenade.impactXRatio!,
      grenade.impactYRatio!,
    );

List<T> _decodeJsonList<T>(
  Object? raw,
  T? Function(Map<String, dynamic> json) fromJson,
) {
  if (raw is! List) return List<T>.unmodifiable(const []);
  final result = <T>[];
  for (final item in raw) {
    final map = _asStringKeyMap(item);
    if (map == null) continue;
    final parsed = fromJson(map);
    if (parsed != null) result.add(parsed);
  }
  return List<T>.unmodifiable(result);
}

@immutable
class OverlayMediaItem {
  final String localPath;
  final int type;
  final int sortOrder;

  const OverlayMediaItem({
    required this.localPath,
    required this.type,
    required this.sortOrder,
  });

  Map<String, dynamic> toJson() => {
        'localPath': localPath,
        'type': type,
        'sortOrder': sortOrder,
      };

  factory OverlayMediaItem.fromJson(Map<String, dynamic> json) {
    return OverlayMediaItem(
      localPath: _readString(json['localPath']),
      type: _readInt(json['type'], MediaType.image),
      sortOrder: _readInt(json['sortOrder'], 0),
    );
  }
}

@immutable
class OverlayStepItem {
  final int stepIndex;
  final String title;
  final String description;
  final List<OverlayMediaItem> medias;

  const OverlayStepItem({
    required this.stepIndex,
    required this.title,
    required this.description,
    required this.medias,
  });

  Map<String, dynamic> toJson() => {
        'stepIndex': stepIndex,
        'title': title,
        'description': description,
        'medias': medias.map((m) => m.toJson()).toList(),
      };

  factory OverlayStepItem.fromJson(Map<String, dynamic> json) {
    return OverlayStepItem(
      stepIndex: _readInt(json['stepIndex'], 0),
      title: _readString(json['title']),
      description: _readString(json['description']),
      medias: _decodeJsonList(json['medias'], OverlayMediaItem.fromJson),
    );
  }
}

@immutable
class OverlayGrenadeItem {
  final int id;
  final String title;
  final int type;
  final double xRatio;
  final double yRatio;
  final List<OverlayStepItem> steps;

  const OverlayGrenadeItem({
    required this.id,
    required this.title,
    required this.type,
    required this.xRatio,
    required this.yRatio,
    required this.steps,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'type': type,
        'xRatio': xRatio,
        'yRatio': yRatio,
        'steps': steps.map((s) => s.toJson()).toList(),
      };

  static OverlayGrenadeItem? _tryFromJson(Map<String, dynamic> json) {
    if (tryReadOverlayInt(json['id']) == null ||
        _tryReadFiniteDouble(json['xRatio']) == null ||
        _tryReadFiniteDouble(json['yRatio']) == null) {
      return null;
    }
    return OverlayGrenadeItem.fromJson(json);
  }

  factory OverlayGrenadeItem.fromJson(Map<String, dynamic> json) {
    return OverlayGrenadeItem(
      id: _readInt(json['id'], 0),
      title: _readString(json['title']),
      type: _readInt(json['type'], GrenadeType.smoke),
      xRatio: readOverlayFiniteDouble(json['xRatio'], 0.0)
          .clamp(0.0, 1.0)
          .toDouble(),
      yRatio: readOverlayFiniteDouble(json['yRatio'], 0.0)
          .clamp(0.0, 1.0)
          .toDouble(),
      steps: _decodeJsonList(json['steps'], OverlayStepItem.fromJson),
    );
  }
}

/// 供悬浮窗独立进程消费的不可变地图快照
@immutable
class OverlayMapSnapshot {
  final int mapId;
  final String mapName;
  final int layerId;
  final String layerAssetPath;
  final String? upperLayerAssetPath;
  final List<OverlayGrenadeItem> grenades;

  const OverlayMapSnapshot({
    required this.mapId,
    required this.mapName,
    required this.layerId,
    required this.layerAssetPath,
    this.upperLayerAssetPath,
    required this.grenades,
  });

  /// 同步加载指定图层的道具、步骤与媒体生成快照
  static OverlayMapSnapshot fromIsar(GameMap map, MapLayer layer) {
    map.layers.loadSync();
    final upperAssetPath = resolveUpperFloorAssetPath(layer, map.layers);
    layer.grenades.loadSync();
    final grenadeItems = List<OverlayGrenadeItem>.unmodifiable(
      layer.grenades
          .where(
            (g) =>
                g.xRatio.isFinite &&
                g.yRatio.isFinite &&
                !_isUnsetThrowPlaceholder(g),
          )
          .map(_grenadeFromIsar),
    );
    return OverlayMapSnapshot(
      mapId: map.id,
      mapName: map.name,
      layerId: layer.id,
      layerAssetPath: layer.assetPath,
      upperLayerAssetPath: upperAssetPath,
      grenades: grenadeItems,
    );
  }

  static OverlayGrenadeItem _grenadeFromIsar(Grenade grenade) {
    grenade.steps.loadSync();
    final sortedSteps = grenade.steps.toList()
      ..sort((a, b) => a.stepIndex.compareTo(b.stepIndex));
    return OverlayGrenadeItem(
      id: grenade.id,
      title: grenade.title,
      type: grenade.type,
      xRatio: grenade.xRatio,
      yRatio: grenade.yRatio,
      steps: List<OverlayStepItem>.unmodifiable(sortedSteps.map(_stepFromIsar)),
    );
  }

  static OverlayStepItem _stepFromIsar(GrenadeStep step) {
    step.medias.loadSync();
    final sortedMedias = step.medias.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return OverlayStepItem(
      stepIndex: step.stepIndex,
      title: step.title,
      description: step.description,
      medias: List<OverlayMediaItem>.unmodifiable(
        sortedMedias.map(
          (m) => OverlayMediaItem(
            localPath: m.localPath,
            type: m.type,
            sortOrder: m.sortOrder,
          ),
        ),
      ),
    );
  }

  Map<String, dynamic> toJson() => {
        'mapId': mapId,
        'mapName': mapName,
        'layerId': layerId,
        'layerAssetPath': layerAssetPath,
        if (upperLayerAssetPath != null)
          'upperLayerAssetPath': upperLayerAssetPath,
        'grenades': grenades.map((g) => g.toJson()).toList(),
      };

  factory OverlayMapSnapshot.fromJson(Map<String, dynamic> json) {
    final rawUpper = _readString(json['upperLayerAssetPath']).trim();
    return OverlayMapSnapshot(
      mapId: _readInt(json['mapId'], 0),
      mapName: _readString(json['mapName']),
      layerId: _readInt(json['layerId'], 0),
      layerAssetPath: _readString(json['layerAssetPath']),
      upperLayerAssetPath: rawUpper.isEmpty ? null : rawUpper,
      grenades: _decodeJsonList(
        json['grenades'],
        OverlayGrenadeItem._tryFromJson,
      ),
    );
  }
}

/// 悬浮窗启动 IPC 握手初始化配置
@immutable
class OverlayInitConfig {
  final double x;
  final double y;
  final int sizeIndex;
  final double opacity;
  final int navSpeedLevel;
  final bool useLegacyIcons;
  final bool showUpperFloorOnLower;
  final Map<HotkeyAction, HotkeyConfig> hotkeys;
  final OverlayMapSnapshot? mapSnapshot;

  const OverlayInitConfig({
    required this.x,
    required this.y,
    required this.sizeIndex,
    required this.opacity,
    required this.navSpeedLevel,
    required this.useLegacyIcons,
    this.showUpperFloorOnLower = false,
    required this.hotkeys,
    required this.mapSnapshot,
  });

  static Map<String, dynamic> encodeHotkeys(
    Map<HotkeyAction, HotkeyConfig> hotkeys,
  ) =>
      encodeHotkeyBindings(hotkeys);

  static Map<HotkeyAction, HotkeyConfig> decodeHotkeys(
    Map<dynamic, dynamic>? raw,
  ) {
    if (raw == null) return const {};
    return Map<HotkeyAction, HotkeyConfig>.unmodifiable(
      decodeHotkeyBindings(raw),
    );
  }

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'sizeIndex': sizeIndex,
        'opacity': opacity,
        'navSpeedLevel': navSpeedLevel,
        'useLegacyIcons': useLegacyIcons,
        'showUpperFloorOnLower': showUpperFloorOnLower,
        'hotkeys': encodeHotkeys(hotkeys),
        'mapSnapshot': mapSnapshot?.toJson(),
      };

  factory OverlayInitConfig.fromJson(Map<String, dynamic> json) {
    final rawSnapshot = _asStringKeyMap(json['mapSnapshot']);
    final rawHotkeys = json['hotkeys'];
    return OverlayInitConfig(
      x: readOverlayFiniteDouble(json['x'], 100.0),
      y: readOverlayFiniteDouble(json['y'], 100.0),
      sizeIndex: _readInt(json['sizeIndex'], 1).clamp(0, 2),
      opacity: normalizeOverlayOpacity(
        readOverlayFiniteDouble(json['opacity'], 0.9),
      ),
      navSpeedLevel: _readInt(json['navSpeedLevel'], 3).clamp(1, 5),
      useLegacyIcons: _readBool(json['useLegacyIcons']),
      showUpperFloorOnLower: _readBool(json['showUpperFloorOnLower']),
      hotkeys: decodeHotkeys(rawHotkeys is Map ? rawHotkeys : null),
      mapSnapshot:
          rawSnapshot != null ? OverlayMapSnapshot.fromJson(rawSnapshot) : null,
    );
  }
}
