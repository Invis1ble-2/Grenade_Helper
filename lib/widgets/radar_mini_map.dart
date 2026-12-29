import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../models/overlay_snapshot.dart';
import '../services/grenade_cluster_service.dart';
import 'path_image_provider.dart';
import 'radar/radar_overlays.dart';
import 'radar/radar_point_layer.dart';

/// 雷达小地图。
class RadarMiniMap extends StatefulWidget {
  final String mapAssetPath;
  final String? underlayMapAssetPath;
  final double underlayOpacity;
  final OverlayGrenadeItem? currentGrenade;
  final List<OverlayGrenadeItem> allGrenades;
  final double width;
  final double height;
  final double zoomLevel;
  final double crosshairX;
  final double crosshairY;
  final bool isSnapped;

  const RadarMiniMap({
    super.key,
    required this.mapAssetPath,
    this.underlayMapAssetPath,
    this.underlayOpacity = 0.55,
    required this.currentGrenade,
    required this.allGrenades,
    required this.crosshairX,
    required this.crosshairY,
    required this.isSnapped,
    this.width = 400,
    this.height = 150,
    this.zoomLevel = 1.3,
  });

  @override
  State<RadarMiniMap> createState() => _RadarMiniMapState();
}

class _RadarMiniMapState extends State<RadarMiniMap>
    with SingleTickerProviderStateMixin {
  static const double _smoothFactor = 0.35;
  static const double _defaultWidth = 400.0;
  static const double _defaultHeight = 150.0;
  static const double _defaultZoom = 1.3;
  static const double _maxDimension = 16384.0;

  late final Ticker _ticker;
  late List<GrenadeCluster> _cachedClusters;
  ImageProvider? _cachedMapImageProvider;
  ImageProvider? _cachedUnderlayImageProvider;

  double _animatedX = 0.5;
  double _animatedY = 0.5;

  double _sanitizeRatio(double value, {double fallback = 0.5}) {
    if (!value.isFinite) return fallback;
    return value.clamp(0.0, 1.0);
  }

  double _sanitizeDimension(double value, double fallback) {
    if (!value.isFinite) return fallback;
    return value.clamp(0.0, _maxDimension);
  }

  double _sanitizeZoom(double value) {
    if (!value.isFinite || value <= 0) return _defaultZoom;
    return value.clamp(0.1, 20.0);
  }

  @override
  void initState() {
    super.initState();
    _animatedX = _sanitizeRatio(widget.crosshairX);
    _animatedY = _sanitizeRatio(widget.crosshairY);
    _cachedClusters = GrenadeClusterService.buildClusters(widget.allGrenades);
    _cachedMapImageProvider = imageProviderFromPath(widget.mapAssetPath);
    _cachedUnderlayImageProvider = _resolveUnderlayProvider();
    _ticker = createTicker(_onTick);
  }

  ImageProvider? _resolveUnderlayProvider() {
    final path = widget.underlayMapAssetPath?.trim();
    if (path == null || path.isEmpty) return null;
    return imageProviderFromPath(path);
  }

  @override
  void didUpdateWidget(covariant RadarMiniMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    final snapshotChanged =
        !identical(oldWidget.allGrenades, widget.allGrenades) ||
            !identical(oldWidget.currentGrenade, widget.currentGrenade);
    if (!identical(oldWidget.allGrenades, widget.allGrenades)) {
      _cachedClusters = GrenadeClusterService.buildClusters(widget.allGrenades);
    }
    if (oldWidget.mapAssetPath != widget.mapAssetPath ||
        snapshotChanged ||
        (_cachedMapImageProvider == null &&
            widget.mapAssetPath.trim().isNotEmpty)) {
      _cachedMapImageProvider = imageProviderFromPath(widget.mapAssetPath);
    }
    if (oldWidget.underlayMapAssetPath != widget.underlayMapAssetPath ||
        snapshotChanged ||
        (_cachedUnderlayImageProvider == null &&
            (widget.underlayMapAssetPath?.trim().isNotEmpty ?? false))) {
      _cachedUnderlayImageProvider = _resolveUnderlayProvider();
    }
    final targetX = _sanitizeRatio(widget.crosshairX);
    final targetY = _sanitizeRatio(widget.crosshairY);
    if (!_animatedX.isFinite) {
      _animatedX = targetX;
    }
    if (!_animatedY.isFinite) {
      _animatedY = targetY;
    }
    if ((targetX - _animatedX).abs() >= 0.001 ||
        (targetY - _animatedY).abs() >= 0.001) {
      if (!_ticker.isActive) {
        _ticker.start();
      }
    }
  }

  void _stopAndResetToTarget(double targetX, double targetY) {
    _ticker.stop();
    if (_animatedX != targetX || _animatedY != targetY) {
      setState(() {
        _animatedX = targetX;
        _animatedY = targetY;
      });
    }
  }

  void _onTick(Duration elapsed) {
    final targetX = _sanitizeRatio(widget.crosshairX);
    final targetY = _sanitizeRatio(widget.crosshairY);
    if (!_animatedX.isFinite || !_animatedY.isFinite) {
      _stopAndResetToTarget(targetX, targetY);
      return;
    }

    final dx = targetX - _animatedX;
    final dy = targetY - _animatedY;
    if (dx.abs() < 0.001 && dy.abs() < 0.001) {
      _stopAndResetToTarget(targetX, targetY);
      return;
    }

    final nextX = _animatedX + dx * _smoothFactor;
    final nextY = _animatedY + dy * _smoothFactor;
    setState(() {
      _animatedX = nextX.clamp(0.0, 1.0);
      _animatedY = nextY.clamp(0.0, 1.0);
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final safeWidth = _sanitizeDimension(widget.width, _defaultWidth);
    final safeHeight = _sanitizeDimension(widget.height, _defaultHeight);
    final safeZoom = _sanitizeZoom(widget.zoomLevel);
    final targetX = _sanitizeRatio(widget.crosshairX);
    final targetY = _sanitizeRatio(widget.crosshairY);
    final safeAnimX = _sanitizeRatio(_animatedX, fallback: targetX);
    final safeAnimY = _sanitizeRatio(_animatedY, fallback: targetY);
    final dx = (targetX - safeAnimX).abs();
    final dy = (targetY - safeAnimY).abs();
    final showPulsingDot = widget.isSnapped && dx < 0.005 && dy < 0.005;
    const double outerBorderWidth = 2.0;
    final innerWidth =
        (safeWidth - outerBorderWidth * 2).clamp(0.0, _maxDimension);
    final innerHeight =
        (safeHeight - outerBorderWidth * 2).clamp(0.0, _maxDimension);

    return Container(
      width: safeWidth,
      height: safeHeight,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: Colors.orange.withValues(alpha: 0.5),
          width: outerBorderWidth,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 10,
            spreadRadius: 2,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          children: [
            _buildZoomedMap(
              safeAnimX,
              safeAnimY,
              innerWidth,
              innerHeight,
              safeZoom,
            ),
            ...buildRadarPointWidgets(
              clusters: _cachedClusters,
              currentGrenade: widget.currentGrenade,
              isSnapped: widget.isSnapped,
              centerX: safeAnimX,
              centerY: safeAnimY,
              width: innerWidth,
              height: innerHeight,
              zoomLevel: safeZoom,
            ),
            if (showPulsingDot)
              const Center(
                child: RadarPulsingDot(color: Colors.orange, size: 14),
              ),
            Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: widget.isSnapped
                      ? Colors.orange.withValues(alpha: 0.3)
                      : Colors.white.withValues(alpha: 0.2),
                  width: 1,
                ),
              ),
            ),
            CustomPaint(
              size: Size(innerWidth, innerHeight),
              painter: RadarCrosshairPainter(isSnapped: widget.isSnapped),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildZoomedMap(
    double centerX,
    double centerY,
    double innerWidth,
    double innerHeight,
    double zoomLevel,
  ) {
    final mapSize = innerWidth > innerHeight ? innerWidth : innerHeight;
    final zoomedSize = mapSize * zoomLevel;
    final offsetX = (0.5 - centerX) * zoomedSize;
    final offsetY = (0.5 - centerY) * zoomedSize;
    final mapImageProvider = _cachedMapImageProvider;
    final underlayImageProvider = _cachedUnderlayImageProvider;
    final safeUnderlayOpacity = widget.underlayOpacity.isFinite
        ? widget.underlayOpacity.clamp(0.0, 1.0).toDouble()
        : 0.55;

    Widget mapChild;
    if (mapImageProvider == null) {
      mapChild = Container(color: Colors.grey[900]);
    } else {
      final primaryImage = Image(
        image: mapImageProvider,
        fit: BoxFit.cover,
        width: zoomedSize,
        height: zoomedSize,
        errorBuilder: (_, __, ___) => Container(color: Colors.grey[900]),
      );
      if (underlayImageProvider == null) {
        mapChild = primaryImage;
      } else {
        mapChild = SizedBox(
          width: zoomedSize,
          height: zoomedSize,
          child: Stack(
            fit: StackFit.passthrough,
            children: [
              ColoredBox(
                color: Colors.black,
                child: Opacity(
                  opacity: safeUnderlayOpacity,
                  child: Image(
                    image: underlayImageProvider,
                    fit: BoxFit.cover,
                    width: zoomedSize,
                    height: zoomedSize,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
              primaryImage,
            ],
          ),
        );
      }
    }

    return SizedBox(
      width: innerWidth,
      height: innerHeight,
      child: ClipRect(
        child: OverflowBox(
          maxWidth: zoomedSize,
          maxHeight: zoomedSize,
          child: Transform.translate(
            offset: Offset(offsetX, offsetY),
            child: mapChild,
          ),
        ),
      ),
    );
  }
}
