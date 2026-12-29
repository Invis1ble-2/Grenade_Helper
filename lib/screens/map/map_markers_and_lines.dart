import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models.dart';
import '../../providers.dart';
import '../../utils/dialog_route_guards.dart';
import '../../utils/map_canvas_geometry.dart';
import '../../widgets/grenade_type_icon.dart';
import 'map_clustering.dart';
import 'map_painters.dart';

export 'map_clustering.dart' show mapTeamColor, mapTypeColor;

// 地图域通用的紧凑图标操作按钮
Widget buildCompactMapActionButton({
  required IconData icon,
  required Color color,
  required VoidCallback? onPressed,
  String? tooltip,
  double iconSize = 18,
}) =>
    IconButton(
      onPressed: onPressed,
      icon: Icon(icon),
      color: color,
      tooltip: tooltip,
      iconSize: iconSize,
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(32, 32),
      ),
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
    );

// 地图域通用的深色表面删除确认弹窗
Future<bool?> showMapDeleteConfirmDialog(
  BuildContext context, {
  required String title,
  required String content,
}) {
  final closeGuard = DialogCloseGuard();
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: Theme.of(ctx).colorScheme.surface,
      scrollable: true,
      title: Text(
        title,
        style: TextStyle(color: Theme.of(ctx).textTheme.bodyLarge?.color),
      ),
      content: Text(
        content,
        style: TextStyle(color: Theme.of(ctx).textTheme.bodySmall?.color),
      ),
      actions: [
        TextButton(
          onPressed: () => closeGuard.pop(ctx, false),
          child: const Text("取消"),
        ),
        TextButton(
          onPressed: () => closeGuard.pop(ctx, true),
          child: const Text("删除", style: TextStyle(color: Colors.red)),
        ),
      ],
    ),
  );
}

// 地图列表与分组弹窗共用的圆形道具类型徽章
class MapGrenadeTypeBadge extends StatelessWidget {
  final int type;
  final Color color;
  final double size;
  final double iconSize;
  final Color backgroundColor;
  final Color? borderColor;
  final double borderWidth;

  const MapGrenadeTypeBadge({
    super.key,
    required this.type,
    required this.color,
    required this.size,
    required this.iconSize,
    required this.backgroundColor,
    this.borderColor,
    this.borderWidth = 2.0,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: backgroundColor,
        shape: BoxShape.circle,
        border: Border.all(color: borderColor ?? color, width: borderWidth),
      ),
      child: GrenadeTypeIcon(type: type, size: iconSize, color: color),
    );
  }
}

// 道具列表与分组芯片使用的亮色映射，保持与主画布图标色值区分
Color mapGroupTypeColor(int type) => switch (type) {
      GrenadeType.smoke => Colors.white,
      GrenadeType.he => Colors.greenAccent,
      GrenadeType.molotov => Colors.deepOrangeAccent,
      GrenadeType.flash => Colors.yellowAccent,
      GrenadeType.wallbang => Colors.lightBlueAccent,
      _ => Colors.white,
    };

String mapTeamName(int team) => switch (team) {
      TeamType.ct => "CT",
      TeamType.t => "T",
      _ => "通用",
    };

String mapTypeName(int type) => switch (type) {
      GrenadeType.smoke => "烟雾",
      GrenadeType.flash => "闪光",
      GrenadeType.molotov => "燃烧",
      GrenadeType.he => "手雷",
      GrenadeType.wallbang => "穿点",
      _ => "",
    };

class MapImpactAreaOverlay extends ConsumerWidget {
  final Grenade grenade;
  final BoxConstraints constraints;

  const MapImpactAreaOverlay({
    super.key,
    required this.grenade,
    required this.constraints,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (grenade.type != GrenadeType.smoke &&
        grenade.type != GrenadeType.molotov) {
      return const SizedBox.shrink();
    }
    final strokes = parseImpactStrokes(grenade.impactAreaStrokes);
    if (strokes.isEmpty) return const SizedBox.shrink();

    final imageBounds =
        computeMapImageBounds(constraints.maxWidth, constraints.maxHeight);
    final color = mapTypeColor(grenade.type);
    final opacity = ref.watch(impactAreaOpacityProvider);

    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: ImpactAreaPainter(
            strokes: strokes,
            color: color,
            imageBounds: imageBounds,
            opacity: opacity,
          ),
        ),
      ),
    );
  }
}

class MapImpactClusterMarker extends StatelessWidget {
  final GrenadeCluster cluster;
  final double markerScale;
  final MapImageBounds imageBounds;
  final bool denseStyle;
  final bool useLegacyMarkers;
  final double? overrideX;
  final double? overrideY;
  final bool isSelected;
  final bool isDragging;
  final bool isJoystickMoving;
  final bool ignorePointer;
  final VoidCallback onTap;
  final GestureLongPressStartCallback? onLongPressStart;
  final GestureLongPressMoveUpdateCallback? onLongPressMoveUpdate;
  final GestureLongPressEndCallback? onLongPressEnd;
  final VoidCallback? onLongPressCancel;

  const MapImpactClusterMarker({
    super.key,
    required this.cluster,
    required this.markerScale,
    required this.imageBounds,
    required this.denseStyle,
    this.useLegacyMarkers = false,
    this.overrideX,
    this.overrideY,
    required this.isSelected,
    required this.isDragging,
    required this.isJoystickMoving,
    this.ignorePointer = false,
    required this.onTap,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onLongPressCancel,
  });

  @override
  Widget build(BuildContext context) {
    if (cluster.grenades.isEmpty) return const SizedBox.shrink();

    const double size = 20.0;
    final useGlowEffects =
        !denseStyle || isDragging || isJoystickMoving || isSelected;
    final impactColor = cluster.grenades.length > 1
        ? Colors.purpleAccent
        : mapTypeColor(cluster.primaryType);

    return ScaledMapCanvasPin(
      xRatio: overrideX ?? cluster.xRatio,
      yRatio: overrideY ?? cluster.yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      halfSize: size / 2,
      ignoring: ignorePointer,
      child: GestureDetector(
        onTap: onTap,
        onLongPressStart: onLongPressStart,
        onLongPressMoveUpdate: onLongPressMoveUpdate,
        onLongPressEnd: onLongPressEnd,
        onLongPressCancel: onLongPressCancel,
        child: Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: (isDragging || isJoystickMoving)
                ? Colors.cyan.withValues(alpha: 0.6)
                : Colors.black.withValues(alpha: denseStyle ? 0.28 : 0.4),
            shape: BoxShape.circle,
            border: Border.all(
              color: (isDragging || isJoystickMoving)
                  ? Colors.cyan
                  : (isSelected ? Colors.white : impactColor),
              width: (isDragging || isJoystickMoving) ? 3 : 2,
            ),
            boxShadow: useGlowEffects
                ? (isDragging || isJoystickMoving)
                    ? [
                        BoxShadow(
                          color: Colors.cyan.withValues(alpha: 0.5),
                          blurRadius: 8,
                          spreadRadius: 3,
                        ),
                      ]
                    : isSelected
                        ? [
                            BoxShadow(
                              color: Colors.white.withValues(alpha: 0.6),
                              blurRadius: 6,
                              spreadRadius: 2,
                            ),
                          ]
                        : [
                            BoxShadow(
                              color: impactColor.withValues(alpha: 0.3),
                              blurRadius: 4,
                              spreadRadius: 1,
                            ),
                          ]
                : null,
          ),
          child: (isDragging || isJoystickMoving)
              ? Icon(
                  Icons.open_with,
                  size: size * 0.6,
                  color: Colors.white,
                )
              : (cluster.grenades.length == 1
                  ? GrenadeTypeIcon(
                      type: cluster.primaryType,
                      size: useLegacyMarkers ? 11 : 12.5,
                      color: impactColor,
                    )
                  : Icon(
                      Icons.close,
                      size: size * 0.6,
                      color: isSelected ? Colors.white : impactColor,
                    )),
        ),
      ),
    );
  }
}

class MapThrowClusterMarker extends StatelessWidget {
  final GrenadeCluster cluster;
  final double markerScale;
  final MapImageBounds imageBounds;
  final bool denseStyle;
  final bool useLegacyMarkers;
  final double? overrideX;
  final double? overrideY;
  final bool ignorePointer;
  final VoidCallback onTap;
  final GestureLongPressStartCallback? onLongPressStart;
  final GestureLongPressMoveUpdateCallback? onLongPressMoveUpdate;
  final GestureLongPressEndCallback? onLongPressEnd;
  final VoidCallback? onLongPressCancel;

  const MapThrowClusterMarker({
    super.key,
    required this.cluster,
    required this.markerScale,
    required this.imageBounds,
    required this.denseStyle,
    required this.useLegacyMarkers,
    this.overrideX,
    this.overrideY,
    this.ignorePointer = false,
    required this.onTap,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onLongPressCancel,
  });

  @override
  Widget build(BuildContext context) {
    final color = mapTeamColor(cluster.primaryTeam);
    final count = cluster.grenades.length;
    final showCountText = count > 1;

    return ScaledMapCanvasPin(
      xRatio: overrideX ?? cluster.xRatio,
      yRatio: overrideY ?? cluster.yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      halfSize: 10.0,
      ignoring: ignorePointer,
      child: GestureDetector(
        onTap: onTap,
        onLongPressStart: onLongPressStart,
        onLongPressMoveUpdate: onLongPressMoveUpdate,
        onLongPressEnd: onLongPressEnd,
        onLongPressCancel: onLongPressCancel,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.3),
                shape: BoxShape.circle,
                border: Border.all(
                  color: color.withValues(alpha: 0.5),
                  width: 2,
                ),
                boxShadow: denseStyle
                    ? null
                    : [
                        if (cluster.hasFavorite)
                          BoxShadow(
                            color: color.withValues(alpha: 0.4),
                            blurRadius: 4,
                            spreadRadius: 1,
                          ),
                      ],
              ),
              child: cluster.hasMultipleTypes
                  ? Icon(
                      Icons.layers,
                      size: 10,
                      color: Colors.purpleAccent.withValues(alpha: 0.9),
                    )
                  : GrenadeTypeIcon(
                      type: cluster.primaryType,
                      size: useLegacyMarkers ? 11 : 12.5,
                      color: mapTypeColor(cluster.primaryType),
                    ),
            ),
            if (showCountText)
              Positioned(
                right: -3,
                top: -3,
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: const BoxDecoration(
                    color: Colors.orange,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '$count',
                    style: const TextStyle(
                      fontSize: 8,
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            if (cluster.hasNewImport && !denseStyle)
              Positioned(
                left: -2,
                top: -2,
                child: Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    color: Colors.red,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ScaledCircleMarkerPin extends StatelessWidget {
  final double xRatio;
  final double yRatio;
  final MapImageBounds imageBounds;
  final double markerScale;
  final double size;
  final Color backgroundColor;
  final Color borderColor;
  final double borderWidth;
  final List<BoxShadow> boxShadow;
  final Widget child;

  const _ScaledCircleMarkerPin({
    required this.xRatio,
    required this.yRatio,
    required this.imageBounds,
    required this.markerScale,
    required this.size,
    required this.backgroundColor,
    required this.borderColor,
    required this.borderWidth,
    required this.boxShadow,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return ScaledMapCanvasPin(
      xRatio: xRatio,
      yRatio: yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      halfSize: size / 2,
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: backgroundColor,
          shape: BoxShape.circle,
          border: Border.all(color: borderColor, width: borderWidth),
          boxShadow: boxShadow,
        ),
        child: child,
      ),
    );
  }
}

class MapThrowPointMarker extends StatelessWidget {
  final Grenade grenade;
  final double markerScale;
  final MapImageBounds imageBounds;
  final bool useLegacyMarkers;

  const MapThrowPointMarker({
    super.key,
    required this.grenade,
    required this.markerScale,
    required this.imageBounds,
    required this.useLegacyMarkers,
  });

  @override
  Widget build(BuildContext context) {
    return _ScaledCircleMarkerPin(
      xRatio: grenade.xRatio,
      yRatio: grenade.yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      size: 20,
      backgroundColor: Colors.black.withValues(alpha: 0.5),
      borderColor: Colors.orangeAccent,
      borderWidth: 2,
      boxShadow: [
        BoxShadow(
          color: Colors.orangeAccent.withValues(alpha: 0.4),
          blurRadius: 4,
          spreadRadius: 1,
        ),
      ],
      child: GrenadeTypeIcon(
        type: grenade.type,
        size: useLegacyMarkers ? 11 : 12.5,
        color: mapTypeColor(grenade.type),
      ),
    );
  }
}

class MapSelectedThrowPointMarker extends StatelessWidget {
  final Grenade grenade;
  final double markerScale;
  final MapImageBounds imageBounds;
  final bool useLegacyMarkers;

  const MapSelectedThrowPointMarker({
    super.key,
    required this.grenade,
    required this.markerScale,
    required this.imageBounds,
    required this.useLegacyMarkers,
  });

  @override
  Widget build(BuildContext context) {
    final typeColor = mapTypeColor(grenade.type);
    return _ScaledCircleMarkerPin(
      xRatio: grenade.xRatio,
      yRatio: grenade.yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      size: 24,
      backgroundColor: Colors.black.withValues(alpha: 0.7),
      borderColor: typeColor,
      borderWidth: 2.5,
      boxShadow: [
        BoxShadow(
          color: typeColor.withValues(alpha: 0.6),
          blurRadius: 8,
          spreadRadius: 3,
        ),
        BoxShadow(
          color: typeColor.withValues(alpha: 0.3),
          blurRadius: 16,
          spreadRadius: 6,
        ),
      ],
      child: GrenadeTypeIcon(
        type: grenade.type,
        size: useLegacyMarkers ? 13 : 15,
        color: typeColor,
      ),
    );
  }
}

class MapSelectedClusterMarker extends StatelessWidget {
  final GrenadeCluster cluster;
  final double markerScale;
  final MapImageBounds imageBounds;
  final bool useLegacyMarkers;

  const MapSelectedClusterMarker({
    super.key,
    required this.cluster,
    required this.markerScale,
    required this.imageBounds,
    required this.useLegacyMarkers,
  });

  @override
  Widget build(BuildContext context) {
    final color = mapTeamColor(cluster.primaryTeam);
    final count = cluster.grenades.length;
    final typeColor = cluster.hasMultipleTypes
        ? Colors.purpleAccent
        : mapTypeColor(cluster.primaryType);

    return ScaledMapCanvasPin(
      xRatio: cluster.xRatio,
      yRatio: cluster.yRatio,
      imageBounds: imageBounds,
      markerScale: markerScale,
      halfSize: 14.0,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.7),
              shape: BoxShape.circle,
              border: Border.all(color: typeColor, width: 2.5),
              boxShadow: [
                BoxShadow(
                  color: typeColor.withValues(alpha: 0.6),
                  blurRadius: 10,
                  spreadRadius: 4,
                ),
                BoxShadow(
                  color: typeColor.withValues(alpha: 0.3),
                  blurRadius: 20,
                  spreadRadius: 8,
                ),
                if (cluster.hasFavorite)
                  BoxShadow(
                    color: color.withValues(alpha: 0.5),
                    blurRadius: 6,
                    spreadRadius: 2,
                  ),
              ],
            ),
            child: cluster.hasMultipleTypes
                ? Icon(Icons.layers, size: 14, color: typeColor)
                : GrenadeTypeIcon(
                    type: cluster.primaryType,
                    size: useLegacyMarkers ? 15 : 17.5,
                    color: typeColor,
                  ),
          ),
          if (count > 1)
            Positioned(
              right: -4,
              top: -4,
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: Colors.orange,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.orange.withValues(alpha: 0.5),
                      blurRadius: 4,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: Text(
                  '$count',
                  style: const TextStyle(
                    fontSize: 9,
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class MapImpactMarker extends StatelessWidget {
  final Grenade grenade;
  final double markerScale;
  final MapImageBounds imageBounds;

  const MapImpactMarker({
    super.key,
    required this.grenade,
    required this.markerScale,
    required this.imageBounds,
  });

  @override
  Widget build(BuildContext context) {
    if (grenade.impactXRatio == null || grenade.impactYRatio == null) {
      return const SizedBox.shrink();
    }
    return _ScaledCircleMarkerPin(
      xRatio: grenade.impactXRatio!,
      yRatio: grenade.impactYRatio!,
      imageBounds: imageBounds,
      markerScale: markerScale,
      size: 16,
      backgroundColor: Colors.black.withValues(alpha: 0.4),
      borderColor: Colors.purpleAccent,
      borderWidth: 2,
      boxShadow: [
        BoxShadow(
          color: Colors.purpleAccent.withValues(alpha: 0.3),
          blurRadius: 4,
          spreadRadius: 1,
        ),
      ],
      child: const Icon(Icons.close, size: 10, color: Colors.purpleAccent),
    );
  }
}

class MapDashedSegmentLine extends StatelessWidget {
  final Grenade grenade;
  final MapImageBounds imageBounds;
  final Color color;
  final double strokeWidth;
  final double dashLength;
  final double gapLength;
  final bool showArrow;
  final double arrowLength;

  const MapDashedSegmentLine({
    super.key,
    required this.grenade,
    required this.imageBounds,
    required this.color,
    required this.strokeWidth,
    required this.dashLength,
    required this.gapLength,
    this.showArrow = false,
    this.arrowLength = 8.0,
  });

  @override
  Widget build(BuildContext context) {
    if (grenade.impactXRatio == null || grenade.impactYRatio == null) {
      return const SizedBox.shrink();
    }
    final start = resolveFiniteSquareCanvasPoint(
      grenade.xRatio,
      grenade.yRatio,
      imageBounds,
    );
    final end = resolveFiniteSquareCanvasPoint(
      grenade.impactXRatio!,
      grenade.impactYRatio!,
      imageBounds,
    );
    if (start == null || end == null) return const SizedBox.shrink();
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomPaint(
          painter: DashedLinePainter(
            start: start,
            end: end,
            color: color,
            strokeWidth: strokeWidth,
            dashLength: dashLength,
            gapLength: gapLength,
            showArrow: showArrow,
            arrowLength: arrowLength,
          ),
        ),
      ),
    );
  }
}

class MapConnectionLine extends ConsumerWidget {
  final Grenade grenade;
  final double scale;
  final MapImageBounds imageBounds;

  const MapConnectionLine({
    super.key,
    required this.grenade,
    required this.scale,
    required this.imageBounds,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lineColorVal = ref.watch(mapLineColorProvider);
    final lineOpacity = ref.watch(mapLineOpacityProvider);
    final lineColor = Color(lineColorVal).withValues(alpha: lineOpacity);
    return MapDashedSegmentLine(
      grenade: grenade,
      imageBounds: imageBounds,
      color: lineColor,
      strokeWidth: 1.5 * scale,
      dashLength: 6 * scale,
      gapLength: 4 * scale,
    );
  }
}

class MapWallbangLine extends StatelessWidget {
  final Grenade grenade;
  final double scale;
  final MapImageBounds imageBounds;

  const MapWallbangLine({
    super.key,
    required this.grenade,
    required this.scale,
    required this.imageBounds,
  });

  @override
  Widget build(BuildContext context) {
    return MapDashedSegmentLine(
      grenade: grenade,
      imageBounds: imageBounds,
      color: Colors.cyanAccent.withValues(alpha: 0.9),
      strokeWidth: 2.0 * scale,
      dashLength: 7 * scale,
      gapLength: 4 * scale,
      showArrow: true,
      arrowLength: 9 * scale,
    );
  }
}
