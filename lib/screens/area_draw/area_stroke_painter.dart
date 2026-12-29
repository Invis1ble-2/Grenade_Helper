import 'package:flutter/material.dart';

import '../../utils/map_canvas_geometry.dart';
import 'area_draw_models.dart';

/// 区域笔画与钢笔多边形画布绘制器
class AreaStrokePainter extends CustomPainter {
  final List<DrawStroke> strokes;
  final List<Offset> currentStroke;
  final double currentStrokeWidthRatio;
  final bool currentIsEraser;
  final bool currentIsSquare;
  final List<Offset> penPoints;
  final Color color;
  final double opacity;
  final DrawImageBounds imageBounds;
  final double markerScale;

  AreaStrokePainter({
    required this.strokes,
    required this.currentStroke,
    required this.currentStrokeWidthRatio,
    required this.currentIsEraser,
    required this.currentIsSquare,
    required this.penPoints,
    required this.color,
    required this.opacity,
    required this.imageBounds,
    required this.markerScale,
  });

  List<Offset> _toValidScreenPoints(List<Offset> points) => [
        for (final ratio in points)
          if (resolveFiniteSquareCanvasPoint(ratio.dx, ratio.dy, imageBounds)
              case final pt?)
            pt,
      ];

  void _drawStroke(
    Canvas canvas,
    List<Offset> points,
    double widthRatio,
    bool isEraser,
    bool isShape, {
    bool isSquare = false,
  }) =>
      paintAreaRegionStroke(
        canvas,
        points: points,
        widthRatio: widthRatio,
        isEraser: isEraser,
        isShape: isShape,
        isSquare: isSquare,
        color: color,
        imageBounds: imageBounds,
        minBrushRatio: kMinAreaBrushRatio,
        maxBrushRatio: kMaxAreaBrushRatio,
      );

  void _drawActivePenOverlay(Canvas canvas) {
    if (penPoints.isEmpty || !isValidSquareImageBounds(imageBounds)) return;
    final screenPts = _toValidScreenPoints(penPoints);
    if (screenPts.isEmpty) return;
    final safeScale =
        (markerScale.isFinite && markerScale > 0) ? markerScale : 1.0;

    final outlinePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.9)
      ..strokeWidth = (1.6 * safeScale).clamp(0.8, 2.5)
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;

    final path = Path()..moveTo(screenPts.first.dx, screenPts.first.dy);
    for (var i = 1; i < screenPts.length; i++) {
      path.lineTo(screenPts[i].dx, screenPts[i].dy);
    }
    if (screenPts.length >= 3) {
      path.close();
    }
    canvas.drawPath(path, outlinePaint);

    final handleRadius = (5.0 * safeScale).clamp(2.5, 7.0);
    for (var i = 0; i < screenPts.length; i++) {
      final isFirst = i == 0 && screenPts.length >= 3;
      final fillPaint = Paint()
        ..color = isFirst ? Colors.greenAccent : Colors.white
        ..style = PaintingStyle.fill;
      final strokePaint = Paint()
        ..color = Colors.black87
        ..strokeWidth = (1.4 * safeScale).clamp(0.7, 2.0)
        ..style = PaintingStyle.stroke;

      final r = isFirst ? handleRadius * 1.25 : handleRadius;
      canvas.drawCircle(screenPts[i], r, fillPaint);
      canvas.drawCircle(screenPts[i], r, strokePaint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0 ||
        !isValidSquareImageBounds(imageBounds)) {
      return;
    }
    final safeOpacity = opacity.isFinite ? opacity.clamp(0.0, 1.0) : 1.0;
    canvas.saveLayer(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white.withValues(alpha: safeOpacity),
    );

    for (final stroke in strokes) {
      _drawStroke(
        canvas,
        stroke.points,
        stroke.widthRatio,
        stroke.isEraser,
        stroke.isShape,
        isSquare: stroke.isSquare,
      );
    }

    if (currentStroke.isNotEmpty) {
      _drawStroke(
        canvas,
        currentStroke,
        currentStrokeWidthRatio,
        currentIsEraser,
        false,
        isSquare: currentIsSquare,
      );
    }

    if (penPoints.length >= 3) {
      _drawStroke(
        canvas,
        penPoints,
        currentStrokeWidthRatio,
        false,
        true,
      );
    }

    canvas.restore();

    if (penPoints.isNotEmpty) {
      _drawActivePenOverlay(canvas);
    }
  }

  @override
  bool shouldRepaint(covariant AreaStrokePainter oldDelegate) => true;
}
