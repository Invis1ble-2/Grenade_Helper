import 'package:flutter/material.dart';

import '../../utils/map_canvas_geometry.dart';
import '../area_draw/area_draw_models.dart';

export '../../widgets/dashed_line_painter.dart' show DashedLinePainter;

/// 方形地图容器内的实际图像布局边界。
typedef PickerImageBounds = SquareImageBounds;

/// 计算 1:1 地图图像在容器内居中缩放后的边界。
PickerImageBounds computePickerImageBounds(
  double containerWidth,
  double containerHeight,
) =>
    computeSquareImageBounds(containerWidth, containerHeight);

// 爆点范围覆盖绘制器，兼容只读预览与实时绘制笔画
class ImpactAreaPainter extends CustomPainter {
  final List<DrawStroke> strokes;
  final List<Offset> currentStroke;
  final double currentStrokeWidth;
  final bool isCurrentEraser;
  final Color color;
  final double opacity;
  final SquareImageBounds imageBounds;

  const ImpactAreaPainter({
    required this.strokes,
    this.currentStroke = const [],
    this.currentStrokeWidth = 15.0,
    this.isCurrentEraser = false,
    required this.color,
    required this.imageBounds,
    required this.opacity,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0 ||
        !opacity.isFinite ||
        !isValidSquareImageBounds(imageBounds)) {
      return;
    }
    // 使用 saveLayer 创建整体透明度图层，避免笔画叠加导致透明度累积
    canvas.saveLayer(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white.withValues(alpha: opacity.clamp(0.0, 1.0)),
    );
    for (final stroke in strokes) {
      if (stroke.points.isEmpty ||
          !stroke.widthRatio.isFinite ||
          stroke.widthRatio <= 0) {
        continue;
      }
      final canvasPoints = _toCanvasPoints(stroke.points);
      if (canvasPoints.isEmpty) continue;
      final width = (stroke.widthRatio * imageBounds.width).clamp(3.0, 120.0);
      paintImpactAreaStrokePath(
        canvas,
        canvasPoints,
        width: width,
        color: color,
        isEraser: stroke.isEraser,
        isShape: stroke.isShape,
        isSquare: stroke.isSquare,
      );
    }
    if (currentStroke.isNotEmpty &&
        currentStrokeWidth.isFinite &&
        currentStrokeWidth > 0) {
      final canvasPoints = _toCanvasPoints(currentStroke);
      if (canvasPoints.isNotEmpty) {
        paintImpactAreaStrokePath(
          canvas,
          canvasPoints,
          width: currentStrokeWidth,
          color: color,
          isEraser: isCurrentEraser,
        );
      }
    }
    canvas.restore();
  }

  List<Offset> _toCanvasPoints(List<Offset> points) {
    final result = <Offset>[];
    for (final pt in points) {
      final mapped = resolveFiniteSquareCanvasPoint(
        pt.dx,
        pt.dy,
        imageBounds,
        minRatio: 0.0,
        maxRatio: 1.0,
      );
      if (mapped != null) result.add(mapped);
    }
    return result;
  }

  @override
  bool shouldRepaint(covariant ImpactAreaPainter oldDelegate) {
    return oldDelegate.strokes != strokes ||
        oldDelegate.currentStroke != currentStroke ||
        oldDelegate.currentStrokeWidth != currentStrokeWidth ||
        oldDelegate.isCurrentEraser != isCurrentEraser ||
        oldDelegate.opacity != opacity ||
        oldDelegate.color != color ||
        oldDelegate.imageBounds != imageBounds;
  }
}
