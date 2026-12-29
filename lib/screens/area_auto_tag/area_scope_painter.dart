import 'package:flutter/material.dart';

import '../../services/area/area_geometry.dart';
import '../../utils/map_canvas_geometry.dart';

/// 区域预览图像在容器内的布局边界。
typedef AreaPreviewImageBounds = SquareImageBounds;

/// 计算 1:1 地图图像在区域预览容器内的居中边界。
AreaPreviewImageBounds computeAreaPreviewImageBounds(
  double containerWidth,
  double containerHeight,
) =>
    computeSquareImageBounds(containerWidth, containerHeight);

/// 区域范围半透明覆盖绘制器。
class AreaScopePainter extends CustomPainter {
  static const double _overlayOpacity = 0.26;

  final List<AreaStrokeData> strokes;
  final Color color;
  final AreaPreviewImageBounds imageBounds;

  const AreaScopePainter({
    required this.strokes,
    required this.color,
    required this.imageBounds,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0 ||
        !isValidSquareImageBounds(imageBounds)) {
      return;
    }
    canvas.saveLayer(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white.withValues(alpha: _overlayOpacity),
    );
    for (final stroke in strokes) {
      paintAreaRegionStroke(
        canvas,
        points: stroke.points,
        widthRatio: stroke.widthRatio,
        isEraser: stroke.isEraser,
        isShape: stroke.isShape,
        isSquare: stroke.isSquare,
        color: color,
        imageBounds: imageBounds,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant AreaScopePainter oldDelegate) {
    return oldDelegate.strokes != strokes ||
        oldDelegate.color != color ||
        oldDelegate.imageBounds != imageBounds;
  }
}
