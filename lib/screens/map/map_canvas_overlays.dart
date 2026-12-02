import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:isar_community/isar.dart';

import '../../models.dart';
import 'map_clustering.dart';
import 'map_impact_dialogs.dart';
import 'map_markers_and_lines.dart';
import 'map_painters.dart';

// 仅剥离正在移动的子簇成员，保留同簇静止成员并重算质心继续渲染
List<GrenadeCluster> _excludeMovingMembers(
  List<GrenadeCluster> clusters,
  GrenadeCluster movingCluster, {
  required bool useImpactCoords,
}) {
  final activeIds = <int>{
    for (final g in movingCluster.grenades)
      if (g.id != 0 && g.id != Isar.autoIncrement) g.id,
  };
  bool isMovingGrenade(Grenade g) {
    if (g.id != 0 && g.id != Isar.autoIncrement) {
      return activeIds.contains(g.id);
    }
    return movingCluster.grenades.any((a) => identical(a, g));
  }

  final result = <GrenadeCluster>[];
  for (final c in clusters) {
    final remaining =
        c.grenades.where((g) => !isMovingGrenade(g)).toList(growable: false);
    if (remaining.isEmpty) continue;
    if (remaining.length == c.grenades.length) {
      result.add(c);
      continue;
    }
    var sumX = 0.0;
    var sumY = 0.0;
    for (final g in remaining) {
      if (useImpactCoords) {
        sumX += g.impactXRatio ?? c.xRatio;
        sumY += g.impactYRatio ?? c.yRatio;
      } else {
        sumX += g.xRatio.isFinite ? g.xRatio : c.xRatio;
        sumY += g.yRatio.isFinite ? g.yRatio : c.yRatio;
      }
    }
    result.add(GrenadeCluster(
      xRatio: sumX / remaining.length,
      yRatio: sumY / remaining.length,
      grenades: remaining,
    ));
  }
  return result;
}

List<GrenadeCluster> _excludeMovingImpactMembers(
  List<GrenadeCluster> clusters,
  GrenadeCluster activeCluster,
) {
  return _excludeMovingMembers(clusters, activeCluster, useImpactCoords: true);
}

List<GrenadeCluster> _excludeMovingThrowMembers(
  List<GrenadeCluster> clusters,
  GrenadeCluster movingCluster,
) {
  return _excludeMovingMembers(clusters, movingCluster, useImpactCoords: false);
}

List<Widget> buildMapMarkerOverlayWidgets({
  required BuildContext context,
  required List<Grenade> list,
  required BoxConstraints constraints,
  required double scale,
  required double markerScale,
  required MapImageBounds imageBounds,
  required MapVisibleRatioRect visibleRatioRect,
  required double pointCullMarginX,
  required double pointCullMarginY,
  required double lineCullMarginX,
  required double lineCullMarginY,
  required bool isEditMode,
  required bool isImpactMode,
  required bool useLegacyMarkers,
  required int currentLayerId,
  required SpawnGrenadePartition spawnPartition,
  required GrenadeCluster? selectedClusterForImpact,
  required int? selectedImpactTypeFilter,
  required int? selectedImpactGroupId,
  Set<int>? validImpactGroupIds,
  required GrenadeCluster? draggingCluster,
  required GrenadeCluster? joystickCluster,
  required GrenadeCluster? draggingImpactCluster,
  required GrenadeCluster? joystickImpactCluster,
  required bool isBatchedClusterLongPressDragActive,
  required List<GrenadeCluster>? frozenThrowBatchClusters,
  required List<GrenadeCluster>? frozenImpactBatchClusters,
  required ValueNotifier<int> batchedDragVisualTick,
  required Map<int, PictureInfo> grenadeTypePictures,
  required double adaptiveClusterThreshold,
  required List<GrenadeCluster> Function(
    List<Grenade> grenades, {
    required double threshold,
  }) getThrowClusters,
  required List<GrenadeCluster> Function(
    List<Grenade> grenades, {
    required double threshold,
  }) getImpactClusters,
  required Widget Function(GrenadeCluster cluster, bool denseStyle)
      buildImpactClusterWidget,
  required Widget Function(GrenadeCluster cluster, bool denseStyle)
      buildThrowClusterWidget,
  required void Function({
    required List<GrenadeCluster> tapClusters,
    required List<GrenadeCluster> paintClusters,
    required bool enableHitTest,
    required bool clustersAreImpact,
  }) setBatchState,
}) {
  bool isThrowPointVisible(Grenade g) {
    if (hasValidImpactPoint(g) &&
        isZeroLengthPointPair(
          g.xRatio,
          g.yRatio,
          g.impactXRatio!,
          g.impactYRatio!,
        )) {
      return false;
    }
    return isRatioPointVisible(
      g.xRatio,
      g.yRatio,
      visibleRect: visibleRatioRect,
      marginX: pointCullMarginX,
      marginY: pointCullMarginY,
    );
  }

  bool isImpactPointVisible(Grenade g) {
    final x = g.impactXRatio;
    final y = g.impactYRatio;
    if (x == null || y == null) return false;
    return isRatioPointVisible(
      x,
      y,
      visibleRect: visibleRatioRect,
      marginX: pointCullMarginX,
      marginY: pointCullMarginY,
    );
  }

  // 映射到流中的最新实例，避免复用旧快照
  final latestById = {for (final g in list) g.id: g};
  final filteredSelectedGrenades = selectedClusterForImpact?.grenades
          .map((g) => latestById[g.id])
          .whereType<Grenade>()
          .toList() ??
      [];

  bool matchesSelectedFilters(Grenade g) {
    if (selectedImpactTypeFilter != null &&
        g.type != selectedImpactTypeFilter) {
      return false;
    }
    if (selectedImpactGroupId == -1) {
      return validImpactGroupIds == null
          ? g.impactGroupId == null
          : isGrenadeUnassignedToGroup(g, validImpactGroupIds);
    }
    if (selectedImpactGroupId != null &&
        g.impactGroupId != selectedImpactGroupId) {
      return false;
    }
    return true;
  }

  final widgets = <Widget>[];
  if (selectedClusterForImpact != null) {
    // 去重避免同一爆点区域笔画重复叠加导致透明度加深
    final visitedStrokes = <String>{};
    for (final g in filteredSelectedGrenades.where(matchesSelectedFilters)) {
      if (g.type != GrenadeType.smoke && g.type != GrenadeType.molotov) {
        continue;
      }
      if (g.impactAreaStrokes != null &&
          g.impactAreaStrokes!.isNotEmpty &&
          !visitedStrokes.contains(g.impactAreaStrokes)) {
        visitedStrokes.add(g.impactAreaStrokes!);
        widgets.add(MapImpactAreaOverlay(
          grenade: g,
          constraints: constraints,
        ));
      }
    }
  }

  final activeImpactCluster = draggingImpactCluster ?? joystickImpactCluster;
  final activeThrowCluster = draggingCluster ?? joystickCluster;

  if (isImpactMode) {
    final impactClusters = getImpactClusters(
      list,
      threshold: adaptiveClusterThreshold,
    );
    final denseMarkerStyle = shouldUseDenseMarkerStyle(
      grenadeCount: list.length,
      clusterCount: impactClusters.length,
    );
    final visibleImpactClusters = impactClusters
        .where((c) =>
            (activeImpactCluster != null &&
                isSameCluster(c, activeImpactCluster)) ||
            isRatioPointVisible(
              c.xRatio,
              c.yRatio,
              visibleRect: visibleRatioRect,
              marginX: pointCullMarginX,
              marginY: pointCullMarginY,
            ))
        .toList(growable: false);
    final useBatchImpactClusterPainter =
        selectedClusterForImpact == null && isImpactMode;

    if (useBatchImpactClusterPainter) {
      final impactClustersForBatch = (isBatchedClusterLongPressDragActive &&
              activeImpactCluster != null &&
              frozenImpactBatchClusters != null)
          ? frozenImpactBatchClusters
          : (activeImpactCluster == null
              ? visibleImpactClusters
              : _excludeMovingImpactMembers(
                  visibleImpactClusters,
                  activeImpactCluster,
                ));
      setBatchState(
        tapClusters: impactClustersForBatch,
        paintClusters: const [],
        enableHitTest: impactClustersForBatch.isNotEmpty,
        clustersAreImpact: true,
      );
      if (impactClustersForBatch.isNotEmpty) {
        widgets.add(
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: ImpactClusterBatchPainter(
                    clusters: impactClustersForBatch,
                    imageBounds: imageBounds,
                    markerScale: markerScale,
                    denseStyle: denseMarkerStyle,
                    textDirection: Directionality.of(context),
                    typePictures:
                        Map<int, PictureInfo>.unmodifiable(grenadeTypePictures),
                    useLegacy: useLegacyMarkers,
                  ),
                ),
              ),
            ),
          ),
        );
      }
      if (activeImpactCluster != null) {
        widgets.add(
          ValueListenableBuilder<int>(
            valueListenable: batchedDragVisualTick,
            builder: (_, __, ___) =>
                buildImpactClusterWidget(activeImpactCluster, denseMarkerStyle),
          ),
        );
      }
    } else {
      widgets.addAll(visibleImpactClusters
          .map((c) => buildImpactClusterWidget(c, denseMarkerStyle)));
    }
  } else {
    final cachedClusters = getThrowClusters(
      spawnPartition.regularGrenades,
      threshold: adaptiveClusterThreshold,
    );
    final visibleClusters = selectedClusterForImpact == null
        ? cachedClusters
        : [
            ...cachedClusters
                .where((c) => isSameCluster(c, selectedClusterForImpact)),
          ];
    if (selectedClusterForImpact != null) {
      for (final entry in spawnPartition.spawnEntries) {
        final c = entry.cluster;
        if (isSameCluster(c, selectedClusterForImpact) &&
            !visibleClusters.any((existing) => isSameCluster(existing, c))) {
          visibleClusters.add(c);
        }
      }
    }
    final visibleClustersInViewport = visibleClusters
        .where((c) =>
            (activeThrowCluster != null &&
                isSameCluster(c, activeThrowCluster)) ||
            isRatioPointVisible(
              c.xRatio,
              c.yRatio,
              visibleRect: visibleRatioRect,
              marginX: pointCullMarginX,
              marginY: pointCullMarginY,
            ))
        .toList(growable: false);
    final rawVisibleSpawnClusters = spawnPartition.spawnEntries
        .map((e) => e.cluster)
        .where((c) => isRatioPointVisible(
              c.xRatio,
              c.yRatio,
              visibleRect: visibleRatioRect,
              marginX: pointCullMarginX,
              marginY: pointCullMarginY,
            ))
        .toList(growable: false);
    final visibleSpawnClusters = activeThrowCluster == null
        ? rawVisibleSpawnClusters
        : _excludeMovingThrowMembers(
            rawVisibleSpawnClusters,
            activeThrowCluster,
          );
    final denseMarkerStyle = shouldUseDenseMarkerStyle(
      grenadeCount: list.length,
      clusterCount: cachedClusters.length,
    );
    final useBatchClusterPainter =
        selectedClusterForImpact == null && !isImpactMode;

    if (useBatchClusterPainter) {
      final throwClustersForBatch = (isBatchedClusterLongPressDragActive &&
              activeThrowCluster != null &&
              frozenThrowBatchClusters != null)
          ? frozenThrowBatchClusters
          : (activeThrowCluster == null
              ? visibleClustersInViewport
              : _excludeMovingThrowMembers(
                  visibleClustersInViewport,
                  activeThrowCluster,
                ));
      final tapClusters = visibleSpawnClusters.isEmpty
          ? throwClustersForBatch
          : [...throwClustersForBatch, ...visibleSpawnClusters];
      setBatchState(
        tapClusters: tapClusters,
        paintClusters: throwClustersForBatch,
        enableHitTest: tapClusters.isNotEmpty,
        clustersAreImpact: false,
      );
      if (throwClustersForBatch.isNotEmpty) {
        widgets.add(
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: ClusterBatchPainter(
                    clusters: throwClustersForBatch,
                    imageBounds: imageBounds,
                    markerScale: markerScale,
                    denseStyle: denseMarkerStyle,
                    textDirection: Directionality.of(context),
                    typePictures:
                        Map<int, PictureInfo>.unmodifiable(grenadeTypePictures),
                    useLegacy: useLegacyMarkers,
                  ),
                ),
              ),
            ),
          ),
        );
      }
      if (activeThrowCluster != null) {
        widgets.add(
          ValueListenableBuilder<int>(
            valueListenable: batchedDragVisualTick,
            builder: (_, __, ___) =>
                buildThrowClusterWidget(activeThrowCluster, denseMarkerStyle),
          ),
        );
      }
    } else {
      widgets.addAll(visibleClustersInViewport
          .map((c) => buildThrowClusterWidget(c, denseMarkerStyle)));
    }
  }

  if (selectedClusterForImpact != null) {
    widgets.addAll(filteredSelectedGrenades
        .where(matchesSelectedFilters)
        .where((g) =>
            (g.type == GrenadeType.wallbang
                ? hasValidWallbangLine(g)
                : hasValidImpactPoint(g)) &&
            isRatioSegmentVisible(
              g.xRatio,
              g.yRatio,
              g.impactXRatio!,
              g.impactYRatio!,
              visibleRect: visibleRatioRect,
              marginX: lineCullMarginX,
              marginY: lineCullMarginY,
            ))
        .map((g) => g.type == GrenadeType.wallbang
            ? MapWallbangLine(
                grenade: g,
                scale: markerScale,
                imageBounds: imageBounds,
              )
            : MapConnectionLine(
                grenade: g,
                scale: markerScale,
                imageBounds: imageBounds,
              )));
  }

  if (!isImpactMode && selectedClusterForImpact != null) {
    final isMovingSelectedThrowCluster = activeThrowCluster != null &&
        isSameCluster(activeThrowCluster, selectedClusterForImpact);
    if (!isMovingSelectedThrowCluster) {
      final subClusters = clusterGrenades(
        filteredSelectedGrenades,
        threshold: adaptiveClusterThreshold,
      );
      if (subClusters.length == 1 && filteredSelectedGrenades.length > 1) {
        if (isRatioPointVisible(
          subClusters.first.xRatio,
          subClusters.first.yRatio,
          visibleRect: visibleRatioRect,
          marginX: pointCullMarginX,
          marginY: pointCullMarginY,
        )) {
          widgets.add(MapSelectedClusterMarker(
            cluster: subClusters.first,
            markerScale: markerScale,
            imageBounds: imageBounds,
            useLegacyMarkers: useLegacyMarkers,
          ));
        }
      } else {
        widgets.addAll(filteredSelectedGrenades.where(isThrowPointVisible).map(
              (g) => MapSelectedThrowPointMarker(
                grenade: g,
                markerScale: markerScale,
                imageBounds: imageBounds,
                useLegacyMarkers: useLegacyMarkers,
              ),
            ));
      }
    }
    widgets.addAll(filteredSelectedGrenades
        .where((g) => hasValidImpactPoint(g) && isImpactPointVisible(g))
        .map((g) => MapImpactMarker(
              grenade: g,
              markerScale: markerScale,
              imageBounds: imageBounds,
            )));
  }

  if (isImpactMode && selectedClusterForImpact != null) {
    final displayGrenades =
        filteredSelectedGrenades.where(matchesSelectedFilters).toList();
    widgets.addAll(displayGrenades.where(isThrowPointVisible).map(
          (g) => MapThrowPointMarker(
            grenade: g,
            markerScale: markerScale,
            imageBounds: imageBounds,
            useLegacyMarkers: useLegacyMarkers,
          ),
        ));
  }

  return widgets;
}
