import 'package:flutter/material.dart';

import '../../widgets/square_brush.dart';
import '../area_draw/area_draw_models.dart';

export '../../widgets/dashed_line_painter.dart' show DashedLinePainter;

/// 方形地图容器内的实际图像布局边界。
typedef PickerImageBounds = ({
  double width,
  double height,
  double offsetX,
  double offsetY,
});

/// 计算 1:1 地图图像在容器内居中缩放后的边界。
PickerImageBounds computePickerImageBounds(
  double containerWidth,
  double containerHeight,
) {
  if (containerWidth <= 0 || containerHeight <= 0) {
    return (width: 0.0, height: 0.0, offsetX: 0.0, offsetY: 0.0);
  }
  const imageAspectRatio = 1.0;
  final containerAspectRatio = containerWidth / containerHeight;
  if (containerAspectRatio > imageAspectRatio) {
    final imageHeight = containerHeight;
    final imageWidth = containerHeight * imageAspectRatio;
    return (
      width: imageWidth,
      height: imageHeight,
      offsetX: (containerWidth - imageWidth) / 2,
      offsetY: 0.0,
    );
  }
  final imageWidth = containerWidth;
  final imageHeight = containerWidth / imageAspectRatio;
  return (
    width: imageWidth,
    height: imageHeight,
    offsetX: 0.0,
    offsetY: (containerHeight - imageHeight) / 2,
  );
}

/// 爆点只读范围覆盖绘制器。
class ImpactAreaPainter extends CustomPainter {
  final List<DrawStroke> strokes;
  final Color color;
  final double opacity;
  final PickerImageBounds imageBounds;

  const ImpactAreaPainter({
    required this.strokes,
    required this.color,
    required this.imageBounds,
    required this.opacity,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.saveLayer(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white.withValues(alpha: opacity),
    );
    for (final stroke in strokes) {
      if (stroke.points.isEmpty) continue;
      final width = (stroke.widthRatio * imageBounds.width).clamp(3.0, 120.0);
      if (!stroke.isShape && stroke.isSquare) {
        final paint = Paint()
          ..color = stroke.isEraser
              ? Colors.transparent
              : color.withValues(alpha: 1.0)
          ..blendMode = stroke.isEraser ? BlendMode.clear : BlendMode.srcOver;
        paintSquareBrush(
          canvas,
          stroke.points.map(_toCanvasPoint).toList(growable: false),
          width,
          paint,
        );
        continue;
      }
      _drawStroke(
        canvas,
        stroke.points,
        width,
        stroke.isEraser,
        stroke.isShape,
      );
    }
    canvas.restore();
  }

  void _drawStroke(
    Canvas canvas,
    List<Offset> points,
    double width,
    bool isEraser,
    bool isShape,
  ) {
    if (points.isEmpty) return;
    if (isShape && points.length < 3) return;
    final paint = Paint()
      ..color = isEraser ? Colors.transparent : color.withValues(alpha: 1.0)
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = isShape ? PaintingStyle.fill : PaintingStyle.stroke;
    if (isEraser) {
      paint.blendMode = BlendMode.clear;
    }

    final path = Path();
    final start = _toCanvasPoint(points[0]);
    path.moveTo(start.dx, start.dy);
    if (points.length == 1) {
      path.lineTo(start.dx, start.dy);
    }
    for (int i = 1; i < points.length; i++) {
      final p = _toCanvasPoint(points[i]);
      path.lineTo(p.dx, p.dy);
    }
    if (isShape) {
      path.close();
    }
    canvas.drawPath(path, paint);
  }

  Offset _toCanvasPoint(Offset ratio) {
    return Offset(
      imageBounds.offsetX + ratio.dx * imageBounds.width,
      imageBounds.offsetY + ratio.dy * imageBounds.height,
    );
  }

  @override
  bool shouldRepaint(covariant ImpactAreaPainter oldDelegate) {
    return oldDelegate.strokes != strokes ||
        oldDelegate.opacity != opacity ||
        oldDelegate.color != color ||
        oldDelegate.imageBounds != imageBounds;
  }
}
