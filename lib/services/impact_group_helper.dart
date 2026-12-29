import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';

import '../models.dart';
import '../screens/area_draw/area_draw_models.dart';
import '../utils/isar_lifecycle_guards.dart' show resolveMonotonicTimestamp;
import 'data/package_sync_helpers.dart';
import 'lan_sync/lan_sync_local_store.dart';

const double _kImpactGroupRadiusSq = 0.02 * 0.02;

bool isWithinImpactRadius(double ax, double ay, double bx, double by) {
  final dx = ax - bx;
  final dy = ay - by;
  return dx * dx + dy * dy < _kImpactGroupRadiusSq;
}

bool isWithinImpactGroupRadius(ImpactGroup group, double x, double y) =>
    isWithinImpactRadius(x, y, group.impactXRatio, group.impactYRatio);

bool _hasSurvivingImpactNearby(Iterable<Grenade> grenades, double x, double y) {
  return grenades.any((g) {
    if (g.type == GrenadeType.wallbang) return false;
    final gx = g.impactXRatio;
    final gy = g.impactYRatio;
    return gx != null && gy != null && isWithinImpactRadius(gx, gy, x, y);
  });
}

Offset? _shiftFiniteImpactPoint(Offset pt, double dx, double dy) {
  final nx = pt.dx + dx;
  final ny = pt.dy + dy;
  if (!nx.isFinite || !ny.isFinite) return null;
  return Offset(nx.clamp(0.0, 1.0), ny.clamp(0.0, 1.0));
}

// 同步平移爆点区域笔画坐标并限制在 0..1 区间
String? translateImpactAreaStrokes(String? strokesJson, double dx, double dy) {
  if (strokesJson == null || strokesJson.isEmpty) return strokesJson;
  if (!dx.isFinite || !dy.isFinite) return strokesJson;
  if (dx.abs() < 1e-9 && dy.abs() < 1e-9) return strokesJson;
  final decoded = AreaDrawCodec.decodeStrokes(strokesJson);
  if (decoded.isEmpty) return strokesJson;
  final shifted = <DrawStroke>[];
  for (final stroke in decoded) {
    final safePoints = <Offset>[];
    for (final pt in stroke.points) {
      final moved = _shiftFiniteImpactPoint(pt, dx, dy);
      if (moved != null) safePoints.add(moved);
    }
    if (safePoints.isEmpty) {
      continue;
    }
    final safeWidth =
        stroke.widthRatio.isFinite ? stroke.widthRatio : kDefaultAreaBrushRatio;
    final safeCenter = stroke.center == null
        ? null
        : _shiftFiniteImpactPoint(stroke.center!, dx, dy);
    shifted.add(
      DrawStroke(
        points: safePoints,
        widthRatio: safeWidth,
        isEraser: stroke.isEraser,
        isShape: stroke.isShape,
        shapeType: stroke.shapeType,
        center: safeCenter,
        isSquare: stroke.isSquare,
      ),
    );
  }
  return AreaDrawCodec.encodeStrokes(shifted);
}

// 应用道具爆点坐标变更，同步平移爆点区域笔画及零长度占位投掷点
void applyImpactPointMoveToGrenade(
  Grenade target,
  double? x,
  double? y, {
  bool clearStrokes = false,
  DateTime? now,
}) {
  final oldX = target.impactXRatio;
  final oldY = target.impactYRatio;
  final isNonWallbang = target.type != GrenadeType.wallbang;
  if (clearStrokes || !isNonWallbang) {
    target.impactAreaStrokes = null;
  } else if (x != null && y != null && oldX != null && oldY != null) {
    target.impactAreaStrokes = translateImpactAreaStrokes(
      target.impactAreaStrokes,
      x - oldX,
      y - oldY,
    );
  }
  if (isNonWallbang &&
      x != null &&
      y != null &&
      oldX != null &&
      oldY != null &&
      isZeroLengthPointPair(target.xRatio, target.yRatio, oldX, oldY)) {
    target.xRatio = x;
    target.yRatio = y;
  }
  target.impactXRatio = x;
  target.impactYRatio = y;
  if (now != null) {
    target.updatedAt = resolveMonotonicImpactGroupTimestamp(
      candidate: now,
      strictlyAfterMs: [target.updatedAt.millisecondsSinceEpoch],
    );
    target.hasLocalEdits = true;
  }
}

// 将持久化道具的爆点相关字段与时间戳回写至内存对象
void syncPersistedGrenadeImpactFields(
  Grenade memory,
  Grenade persisted, {
  bool syncDescription = false,
}) {
  memory.xRatio = persisted.xRatio;
  memory.yRatio = persisted.yRatio;
  memory.impactXRatio = persisted.impactXRatio;
  memory.impactYRatio = persisted.impactYRatio;
  memory.impactAreaStrokes = persisted.impactAreaStrokes;
  memory.impactGroupId = persisted.impactGroupId;
  if (syncDescription) {
    memory.description = persisted.description;
  }
  memory.updatedAt = persisted.updatedAt;
  memory.hasLocalEdits = true;
}

String _groupTombstoneKey(
  String mapName,
  String layerName,
  ImpactGroup group, {
  double? x,
  double? y,
}) =>
    buildImpactGroupTombstoneKey(
      mapName: mapName,
      layerName: layerName,
      type: group.type,
      name: group.name,
      impactXRatio: x ?? group.impactXRatio,
      impactYRatio: y ?? group.impactYRatio,
    );

DeletedImpactGroupSnapshot _groupToDeletedSnapshot(
  String mapName,
  String layerName,
  ImpactGroup group,
) =>
    (
      mapName: mapName,
      layerName: layerName,
      type: group.type,
      name: group.name,
      impactXRatio: group.impactXRatio,
      impactYRatio: group.impactYRatio,
      updatedAtMs: group.updatedAt.millisecondsSinceEpoch,
    );

// 已删除空爆点分组的墓碑快照数据
typedef DeletedImpactGroupSnapshot = ({
  String mapName,
  String layerName,
  int type,
  String name,
  double impactXRatio,
  double impactYRatio,
  int updatedAtMs,
});

// 移动或合并删除爆点分组的墓碑快照数据
typedef MovedImpactGroupSnapshot = ({
  ImpactGroup group,
  double oldX,
  double oldY,
  int oldUpdatedAtMs,
  bool deleted,
});

// 事务内清理已孤立且原处无其他爆点的空分组并返回待写墓碑快照
Future<DeletedImpactGroupSnapshot?> detachAndDeleteEmptyImpactGroupInTxn(
  Isar isar,
  int groupId,
) async {
  final oldGroup = await isar.impactGroups.get(groupId);
  if (oldGroup == null) return null;
  final memberCount =
      await isar.grenades.filter().impactGroupIdEqualTo(groupId).count();
  if (memberCount > 0) return null;
  final layerGrenades = await isar.grenades
      .filter()
      .layer((q) => q.idEqualTo(oldGroup.layerId))
      .findAll();
  if (_hasSurvivingImpactNearby(
    layerGrenades,
    oldGroup.impactXRatio,
    oldGroup.impactYRatio,
  )) {
    return null;
  }
  final scope = await loadImpactGroupLayerScope(isar, oldGroup.layerId);
  final snapshot = scope == null
      ? null
      : _groupToDeletedSnapshot(scope.mapName, scope.layerName, oldGroup);
  await isar.impactGroups.delete(oldGroup.id);
  return snapshot;
}

// 构建单条爆点分组删除同步墓碑条目
LanSyncEntityTombstoneEntry buildImpactGroupTombstoneEntry({
  required String mapName,
  required String layerName,
  required int type,
  required String name,
  required double impactXRatio,
  required double impactYRatio,
  required int deletedAtMs,
  String? precomputedEntityKey,
}) {
  final entityKey = precomputedEntityKey ??
      buildImpactGroupTombstoneKey(
        mapName: mapName,
        layerName: layerName,
        type: type,
        name: name,
        impactXRatio: impactXRatio,
        impactYRatio: impactYRatio,
      );
  return LanSyncEntityTombstoneEntry(
    entityType: LanSyncEntityTombstoneType.impactGroup,
    entityKey: entityKey,
    mapName: mapName,
    deletedAt: deletedAtMs,
    payload: {
      'name': name,
      'layerName': layerName,
      'type': type,
      'impactXRatio': impactXRatio,
      'impactYRatio': impactYRatio,
    },
  );
}

// 为事务内删除的空爆点分组批量写入单调递增同步墓碑
Future<void> recordDeletedImpactGroupTombstones(
  Iterable<DeletedImpactGroupSnapshot> snapshots, {
  DateTime? deletedAt,
}) async {
  final list = snapshots.toList(growable: false);
  if (list.isEmpty) return;
  final baseDeletedAt = deletedAt ?? DateTime.now();
  final existingMsByMap = <String, Map<String, int>>{};
  final keysByMap = <String, Set<String>>{};
  final prepared = <({
    DeletedImpactGroupSnapshot snapshot,
    String trimmedMap,
    String entityKey,
  })>[];
  for (final s in list) {
    final trimmedMap = s.mapName.trim();
    final key = buildImpactGroupTombstoneKey(
      mapName: s.mapName,
      layerName: s.layerName,
      type: s.type,
      name: s.name,
      impactXRatio: s.impactXRatio,
      impactYRatio: s.impactYRatio,
    );
    prepared.add((snapshot: s, trimmedMap: trimmedMap, entityKey: key));
    if (trimmedMap.isNotEmpty) {
      keysByMap.putIfAbsent(trimmedMap, () => <String>{}).add(key);
    }
  }
  for (final entry in keysByMap.entries) {
    existingMsByMap[entry.key] =
        await loadExistingImpactGroupTombstoneDeletedAtMs(
      mapName: entry.key,
      entityKeys: entry.value,
    );
  }
  final entries = <LanSyncEntityTombstoneEntry>[
    for (final item in prepared)
      buildImpactGroupTombstoneEntry(
        mapName: item.snapshot.mapName,
        layerName: item.snapshot.layerName,
        type: item.snapshot.type,
        name: item.snapshot.name,
        impactXRatio: item.snapshot.impactXRatio,
        impactYRatio: item.snapshot.impactYRatio,
        deletedAtMs: resolveMonotonicImpactGroupTimestamp(
          candidate: baseDeletedAt,
          strictlyAfterMs: [
            item.snapshot.updatedAtMs,
            existingMsByMap[item.trimmedMap]?[item.entityKey],
          ],
        ).millisecondsSinceEpoch,
        precomputedEntityKey: item.entityKey,
      ),
  ];
  await LanSyncLocalStore().upsertEntityTombstones(entries);
}

// 为事务内删除的单个空爆点分组写入同步墓碑
Future<void> recordDeletedImpactGroupTombstone(
  DeletedImpactGroupSnapshot snapshot, {
  DateTime? deletedAt,
}) =>
    recordDeletedImpactGroupTombstones([snapshot], deletedAt: deletedAt);

// 事务内清理编辑后空置及旧坐标附近无主爆点分组并返回墓碑快照
Future<List<DeletedImpactGroupSnapshot>>
    cleanupOrphanedImpactGroupsAfterEditInTxn({
  required Isar isar,
  required Grenade target,
  required int? prevGroupId,
  required bool wasNonWallbangImpact,
  required double? oldX,
  required double? oldY,
  required bool checkUnboundNearOld,
}) async {
  final snapshots = <DeletedImpactGroupSnapshot>[];
  if (!isar.isOpen) return snapshots;
  final deletedIds = <int>{};
  if (prevGroupId != null && target.impactGroupId == null) {
    final snap = await detachAndDeleteEmptyImpactGroupInTxn(isar, prevGroupId);
    if (!isar.isOpen) return snapshots;
    if (snap != null) {
      snapshots.add(snap);
      deletedIds.add(prevGroupId);
    }
  }
  if (!checkUnboundNearOld ||
      !wasNonWallbangImpact ||
      oldX == null ||
      oldY == null) {
    return snapshots;
  }
  await target.layer.load();
  if (!isar.isOpen) return snapshots;
  final layer = target.layer.value;
  if (layer == null) return snapshots;
  await layer.map.load();
  if (!isar.isOpen) return snapshots;
  final map = layer.map.value;

  final layerGrenades = await isar.grenades
      .filter()
      .layer((q) => q.idEqualTo(layer.id))
      .findAll();
  if (!isar.isOpen) return snapshots;
  final boundGroupIds = <int>{};
  final survivingPoints = <({double x, double y})>[];
  for (final g in layerGrenades) {
    if (g.impactGroupId != null) {
      boundGroupIds.add(g.impactGroupId!);
    }
    if (g.type != GrenadeType.wallbang &&
        g.impactXRatio != null &&
        g.impactYRatio != null) {
      survivingPoints.add((x: g.impactXRatio!, y: g.impactYRatio!));
    }
  }

  bool hasSurvivingNear(double px, double py) =>
      survivingPoints.any((pt) => isWithinImpactRadius(pt.x, pt.y, px, py));
  if (hasSurvivingNear(oldX, oldY)) return snapshots;

  final layerGroups =
      await isar.impactGroups.filter().layerIdEqualTo(layer.id).findAll();
  if (!isar.isOpen) return snapshots;
  final idsToDelete = <int>[];
  for (final group in layerGroups) {
    if (deletedIds.contains(group.id) || boundGroupIds.contains(group.id)) {
      continue;
    }
    if (!isWithinImpactGroupRadius(group, oldX, oldY)) continue;
    if (hasSurvivingNear(group.impactXRatio, group.impactYRatio)) continue;
    idsToDelete.add(group.id);
    if (map != null) {
      snapshots.add(_groupToDeletedSnapshot(map.name, layer.name, group));
    }
  }
  if (idsToDelete.isNotEmpty) {
    await isar.impactGroups.deleteAll(idsToDelete);
  }
  return snapshots;
}

// 事务内按候选分组或旧爆点邻域批量清理孤立爆点分组并收集墓碑快照
Future<void> cleanupOrphanedImpactGroupsByCandidatesInTxn({
  required Isar isar,
  required Set<int> candidateGroupIds,
  required Map<int, List<({double x, double y})>> oldImpactCoordsByLayer,
  Set<String> preservedSemanticKeys = const {},
  List<DeletedImpactGroupSnapshot>? outSnapshots,
}) async {
  if (!isar.isOpen ||
      (candidateGroupIds.isEmpty && oldImpactCoordsByLayer.isEmpty)) {
    return;
  }
  final affectedLayerIds = <int>{...oldImpactCoordsByLayer.keys};
  if (candidateGroupIds.isNotEmpty) {
    final referencedGroups =
        await isar.impactGroups.getAll(candidateGroupIds.toList());
    if (!isar.isOpen) return;
    for (final group in referencedGroups) {
      if (group != null) {
        affectedLayerIds.add(group.layerId);
      }
    }
  }
  for (final layerId in affectedLayerIds) {
    if (!isar.isOpen) return;
    final layerGroups =
        await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
    if (!isar.isOpen) return;
    if (layerGroups.isEmpty) continue;

    MapLayer? layer;
    GameMap? map;
    if (preservedSemanticKeys.isNotEmpty || outSnapshots != null) {
      layer = await isar.mapLayers.get(layerId);
      if (!isar.isOpen) return;
      if (layer != null) {
        await layer.map.load();
        if (!isar.isOpen) return;
        map = layer.map.value;
      }
    }
    final oldCoords = oldImpactCoordsByLayer[layerId] ?? const [];
    final candidates = layerGroups.where((group) {
      if (preservedSemanticKeys.isNotEmpty &&
          layer != null &&
          map != null &&
          map.name.trim().isNotEmpty) {
        if (preservedSemanticKeys
            .contains(_groupTombstoneKey(map.name, layer.name, group))) {
          return false;
        }
      }
      if (candidateGroupIds.contains(group.id)) return true;
      return oldCoords
          .any((pt) => isWithinImpactGroupRadius(group, pt.x, pt.y));
    }).toList(growable: false);
    if (candidates.isEmpty) continue;

    final remainingLayerGrenades = await isar.grenades
        .filter()
        .layer((q) => q.idEqualTo(layerId))
        .findAll();
    if (!isar.isOpen) return;
    final groupsToDelete = <ImpactGroup>[];
    for (final group in candidates) {
      final refCount =
          await isar.grenades.filter().impactGroupIdEqualTo(group.id).count();
      if (!isar.isOpen) return;
      if (refCount > 0) continue;
      if (!_hasSurvivingImpactNearby(
        remainingLayerGrenades,
        group.impactXRatio,
        group.impactYRatio,
      )) {
        groupsToDelete.add(group);
      }
    }
    if (groupsToDelete.isEmpty) continue;

    final deleteIdSet = groupsToDelete.map((g) => g.id).toSet();
    if (outSnapshots != null &&
        layer != null &&
        map != null &&
        map.name.trim().isNotEmpty) {
      final survivingSemanticKeys = <String>{
        for (final other in layerGroups)
          if (!deleteIdSet.contains(other.id))
            _groupTombstoneKey(map.name, layer.name, other),
      };
      for (final group in groupsToDelete) {
        final entityKey = _groupTombstoneKey(map.name, layer.name, group);
        if (survivingSemanticKeys.contains(entityKey)) continue;
        outSnapshots.add(_groupToDeletedSnapshot(map.name, layer.name, group));
      }
    }
    await isar.impactGroups.deleteAll(deleteIdSet.toList());
  }
}

// 解析严格晚于既有墓碑时间戳的单调时间
DateTime resolveMonotonicImpactGroupTimestamp({
  DateTime? candidate,
  Iterable<int?> strictlyAfterMs = const [],
}) =>
    resolveMonotonicTimestamp(
      candidate: candidate,
      strictlyAfterMs: strictlyAfterMs,
    );

// 安全读取图层名称与所属地图名称用于语义键定位
Future<({String mapName, String layerName})?> loadImpactGroupLayerScope(
  Isar isar,
  int layerId,
) async {
  if (!isar.isOpen) return null;
  final layer = await isar.mapLayers.get(layerId);
  if (layer == null) return null;
  await layer.map.load();
  final map = layer.map.value;
  if (map == null) return null;
  return (mapName: map.name, layerName: layer.name);
}

// 查询指定爆点分组语义键在本地存储中的最新墓碑时间戳，异常时静默兜底
Future<Map<String, int>> loadExistingImpactGroupTombstoneDeletedAtMs({
  required String mapName,
  required Iterable<String> entityKeys,
}) async {
  final trimmedMap = mapName.trim();
  final keys =
      entityKeys.map((k) => k.trim()).where((k) => k.isNotEmpty).toSet();
  if (trimmedMap.isEmpty || keys.isEmpty) return const {};
  try {
    final tombstones = await LanSyncLocalStore().loadEntityTombstones(
      entityTypes: const [LanSyncEntityTombstoneType.impactGroup],
      entityKeys: keys,
      mapKeys: [trimmedMap],
    );
    final result = <String, int>{};
    for (final entry in tombstones.values) {
      final prev = result[entry.entityKey];
      if (prev == null || entry.deletedAt > prev) {
        result[entry.entityKey] = entry.deletedAt;
      }
    }
    return result;
  } catch (_) {
    return const {};
  }
}

// 清理不晚于当前实体更新时间的目标爆点分组旧墓碑，异常时静默兜底
Future<void> clearStaleImpactGroupTombstones({
  required String mapName,
  required Iterable<({String entityKey, int maxDeletedAtMs})> targets,
}) async {
  final trimmedMap = mapName.trim();
  if (trimmedMap.isEmpty) return;
  try {
    await LanSyncLocalStore().removeStaleEntityTombstones([
      for (final item in targets)
        (
          entityType: LanSyncEntityTombstoneType.impactGroup,
          entityKey: item.entityKey,
          mapName: trimmedMap,
          updatedAtMs: item.maxDeletedAtMs,
        ),
    ]);
  } catch (_) {}
}

// 记录移动或删除爆点分组产生的旧位置单调递增墓碑并推高新位置时间戳
Future<void> recordMovedImpactGroupTombstones({
  required Isar isar,
  required String mapName,
  required Map<int, String> layerNamesById,
  required List<MovedImpactGroupSnapshot> movedGroups,
  required List<ImpactGroup> unmovedGroups,
  required DateTime deletedAt,
}) async {
  if (movedGroups.isEmpty) return;
  final occupiedKeys = <String>{};
  void addOccupiedGroup(ImpactGroup other) {
    final otherLayerName = layerNamesById[other.layerId];
    if (otherLayerName == null || otherLayerName.isEmpty) return;
    occupiedKeys.add(_groupTombstoneKey(mapName, otherLayerName, other));
  }

  for (final other in unmovedGroups) {
    addOccupiedGroup(other);
  }
  for (final moved in movedGroups) {
    if (!moved.deleted) {
      addOccupiedGroup(moved.group);
    }
  }

  final pendingOldEntries =
      <({MovedImpactGroupSnapshot moved, String layerName, String oldKey})>[];
  final pendingOldKeys = <String>{};
  final revivedTargets =
      <({ImpactGroup group, String layerName, String newKey})>[];
  for (final moved in movedGroups) {
    final group = moved.group;
    final layerName = layerNamesById[group.layerId];
    if (layerName == null || layerName.isEmpty) continue;
    final oldKey = _groupTombstoneKey(
      mapName,
      layerName,
      group,
      x: moved.oldX,
      y: moved.oldY,
    );
    var skipOldKey = false;
    if (!moved.deleted) {
      final newKey = _groupTombstoneKey(mapName, layerName, group);
      revivedTargets.add((group: group, layerName: layerName, newKey: newKey));
      skipOldKey = oldKey == newKey;
    }
    if (skipOldKey || occupiedKeys.contains(oldKey)) continue;
    pendingOldKeys.add(oldKey);
    pendingOldEntries.add((moved: moved, layerName: layerName, oldKey: oldKey));
  }
  if (pendingOldEntries.isNotEmpty) {
    final existingOldTombstones =
        await loadExistingImpactGroupTombstoneDeletedAtMs(
      mapName: mapName,
      entityKeys: pendingOldKeys,
    );
    final entries = <LanSyncEntityTombstoneEntry>[
      for (final item in pendingOldEntries)
        buildImpactGroupTombstoneEntry(
          mapName: mapName,
          layerName: item.layerName,
          type: item.moved.group.type,
          name: item.moved.group.name,
          impactXRatio: item.moved.oldX,
          impactYRatio: item.moved.oldY,
          deletedAtMs: resolveMonotonicImpactGroupTimestamp(
            candidate: deletedAt,
            strictlyAfterMs: [
              item.moved.oldUpdatedAtMs,
              existingOldTombstones[item.oldKey],
            ],
          ).millisecondsSinceEpoch,
          precomputedEntityKey: item.oldKey,
        ),
    ];
    try {
      await LanSyncLocalStore().upsertEntityTombstones(entries);
    } catch (e, st) {
      debugPrint('记录爆点分组墓碑失败: $e\n$st');
    }
  }
  if (revivedTargets.isEmpty) return;

  final existingTombstones = await loadExistingImpactGroupTombstoneDeletedAtMs(
    mapName: mapName,
    entityKeys: revivedTargets.map((t) => t.newKey),
  );
  final needsBump = <({
    ImpactGroup group,
    String layerName,
    String newKey,
    int nextUpdatedAtMs,
  })>[];
  final cleanupMaxMsByKey = <String, int>{};
  for (final target in revivedTargets) {
    final currentMs = target.group.updatedAt.millisecondsSinceEpoch;
    final staleMs = existingTombstones[target.newKey];
    final prevCleanup = cleanupMaxMsByKey[target.newKey];
    if (prevCleanup == null || currentMs > prevCleanup) {
      cleanupMaxMsByKey[target.newKey] = currentMs;
    }
    if (staleMs != null && staleMs >= currentMs) {
      needsBump.add((
        group: target.group,
        layerName: target.layerName,
        newKey: target.newKey,
        nextUpdatedAtMs: staleMs + 1,
      ));
    }
  }
  if (needsBump.isNotEmpty && isar.isOpen) {
    try {
      await isar.writeTxn(() async {
        if (!isar.isOpen) return;
        for (final item in needsBump) {
          final fresh = await isar.impactGroups.get(item.group.id);
          if (fresh == null) continue;
          if (_groupTombstoneKey(mapName, item.layerName, fresh) !=
              item.newKey) {
            continue;
          }
          var persistedMs = fresh.updatedAt.millisecondsSinceEpoch;
          if (persistedMs < item.nextUpdatedAtMs) {
            final bumpedAt = DateTime.fromMillisecondsSinceEpoch(
              item.nextUpdatedAtMs,
              isUtc: fresh.updatedAt.isUtc,
            );
            fresh.updatedAt = bumpedAt;
            await isar.impactGroups.put(fresh);
            item.group.updatedAt = bumpedAt;
            persistedMs = item.nextUpdatedAtMs;
          }
          final prevCleanup = cleanupMaxMsByKey[item.newKey];
          if (prevCleanup == null || persistedMs > prevCleanup) {
            cleanupMaxMsByKey[item.newKey] = persistedMs;
          }
        }
      });
    } on IsarError catch (e, st) {
      debugPrint('补推移动爆点分组时间戳失败: $e\n$st');
    } catch (e, st) {
      debugPrint('补推移动爆点分组时间戳异常: $e\n$st');
    }
  }
  await clearStaleImpactGroupTombstones(
    mapName: mapName,
    targets: [
      for (final entry in cleanupMaxMsByKey.entries)
        (entityKey: entry.key, maxDeletedAtMs: entry.value),
    ],
  );
}
