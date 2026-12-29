import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';

import '../widgets/square_brush.dart';

// 正方形地图图像在容器内按 BoxFit.contain 居中布局后的边界
typedef SquareImageBounds = ({
  double width,
  double height,
  double offsetX,
  double offsetY,
});

// 校验正方形地图容器边界是否有限且有效
bool isValidSquareImageBounds(SquareImageBounds bounds) {
  return bounds.width.isFinite &&
      bounds.height.isFinite &&
      bounds.offsetX.isFinite &&
      bounds.offsetY.isFinite &&
      bounds.width > 0 &&
      bounds.height > 0;
}

// 计算 1:1 正方形地图图像在容器内居中缩放后的边界
SquareImageBounds computeSquareImageBounds(
  double containerWidth,
  double containerHeight,
) {
  if (!containerWidth.isFinite ||
      !containerHeight.isFinite ||
      containerWidth <= 0 ||
      containerHeight <= 0) {
    return (width: 0.0, height: 0.0, offsetX: 0.0, offsetY: 0.0);
  }
  final side = math.min(containerWidth, containerHeight);
  return (
    width: side,
    height: side,
    offsetX: (containerWidth - side) / 2,
    offsetY: (containerHeight - side) / 2,
  );
}

// 将归一化比值坐标安全钳制并转换为有限画布坐标
Offset? resolveFiniteSquareCanvasPoint(
  double xRatio,
  double yRatio,
  SquareImageBounds imageBounds, {
  double minRatio = -1.0,
  double maxRatio = 2.0,
}) {
  if (!xRatio.isFinite ||
      !yRatio.isFinite ||
      !isValidSquareImageBounds(imageBounds)) {
    return null;
  }
  final safeX = xRatio.clamp(minRatio, maxRatio);
  final safeY = yRatio.clamp(minRatio, maxRatio);
  final cx = imageBounds.offsetX + safeX * imageBounds.width;
  final cy = imageBounds.offsetY + safeY * imageBounds.height;
  if (!cx.isFinite || !cy.isFinite) return null;
  return Offset(cx, cy);
}

// 在正方形地图画布上按比例坐标居中定位并反缩放的子组件外壳
class ScaledMapCanvasPin extends StatelessWidget {
  final double xRatio;
  final double yRatio;
  final SquareImageBounds imageBounds;
  final double markerScale;
  final double halfSize;
  final bool ignoring;
  final Widget child;

  const ScaledMapCanvasPin({
    super.key,
    required this.xRatio,
    required this.yRatio,
    required this.imageBounds,
    required this.markerScale,
    required this.halfSize,
    this.ignoring = true,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (!markerScale.isFinite || markerScale <= 0) {
      return const SizedBox.shrink();
    }
    final center = resolveFiniteSquareCanvasPoint(xRatio, yRatio, imageBounds);
    if (center == null) return const SizedBox.shrink();
    return Positioned(
      left: center.dx - halfSize,
      top: center.dy - halfSize,
      child: IgnorePointer(
        ignoring: ignoring,
        child: Transform.scale(
          scale: markerScale,
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
  }
}

// 将全局点击坐标换算为正方形地图区域内的相对比值坐标
Offset? globalPositionToSquareRatio(
  GlobalKey stackKey,
  Offset globalPosition,
) {
  final box = stackKey.currentContext?.findRenderObject() as RenderBox?;
  if (box == null) return null;
  final localPosition = box.globalToLocal(globalPosition);
  final size = box.size;
  final bounds = computeSquareImageBounds(size.width, size.height);
  if (bounds.width <= 0 || bounds.height <= 0) return null;
  return Offset(
    (localPosition.dx - bounds.offsetX) / bounds.width,
    (localPosition.dy - bounds.offsetY) / bounds.height,
  );
}

// 重挂 PhotoView 前复位控制器并同步 prevValue，避免首帧沿用旧缩放
void resetPhotoViewOnReattach(PhotoViewController controller) {
  controller.reset();
  controller.prevValue = controller.value;
}

// 以鼠标指针为中心响应滚轮缩放并补偿 PhotoView 偏移
void handlePhotoViewWheelZoom(
  PhotoViewController controller,
  PointerScrollEvent event,
  Size viewportSize, {
  double minScaleMultiplier = 0.8,
  double maxScaleMultiplier = 5.0,
  Size? childSize,
}) {
  final viewportWidth = viewportSize.width;
  final viewportHeight = viewportSize.height;
  if (!viewportWidth.isFinite ||
      !viewportHeight.isFinite ||
      viewportWidth <= 0 ||
      viewportHeight <= 0) {
    return;
  }
  final scrollDelta = event.scrollDelta.dy;
  if (!scrollDelta.isFinite || scrollDelta == 0) return;

  final double baseScale;
  final double minScale;
  final double maxScale;
  if (childSize != null) {
    if (!childSize.width.isFinite ||
        !childSize.height.isFinite ||
        childSize.width <= 0 ||
        childSize.height <= 0) {
      return;
    }
    final containedScale = math.min(
      viewportWidth / childSize.width,
      viewportHeight / childSize.height,
    );
    final coveredScale = math.max(
      viewportWidth / childSize.width,
      viewportHeight / childSize.height,
    );
    baseScale = containedScale;
    minScale = containedScale * minScaleMultiplier;
    maxScale = math.max(minScale, coveredScale * maxScaleMultiplier);
  } else {
    baseScale = 1.0;
    minScale = minScaleMultiplier;
    maxScale = maxScaleMultiplier;
  }

  final currentScale = controller.scale ?? baseScale;
  final currentPosition = controller.position;
  if (!currentScale.isFinite ||
      currentScale <= 0 ||
      !currentPosition.dx.isFinite ||
      !currentPosition.dy.isFinite ||
      !event.localPosition.dx.isFinite ||
      !event.localPosition.dy.isFinite) {
    return;
  }

  final zoomFactor = scrollDelta > 0 ? 0.9 : 1.1;
  final newScale = (currentScale * zoomFactor).clamp(minScale, maxScale);
  if (!newScale.isFinite || (newScale - currentScale).abs() < 0.0001) return;

  final viewportCenter = Offset(viewportWidth / 2, viewportHeight / 2);
  final cursorPosition = event.localPosition - viewportCenter;
  final scaleRatio = newScale / currentScale;
  final newPosition =
      cursorPosition * (1 - scaleRatio) + currentPosition * scaleRatio;
  if (!newPosition.dx.isFinite || !newPosition.dy.isFinite) return;

  // 先更新 scale 再更新 position，避免 clampPosition 覆写 prevValue 导致缩放状态滞留 initial
  controller.scale = newScale;
  controller.position = newPosition;
}

// 渲染爆点范围单条笔画或填充形状
void paintImpactAreaStrokePath(
  Canvas canvas,
  List<Offset> canvasPoints, {
  required double width,
  required Color color,
  required bool isEraser,
  bool isShape = false,
  bool isSquare = false,
}) {
  if (canvasPoints.isEmpty) return;
  if (!isShape && isSquare) {
    final paint = Paint()
      ..color = isEraser ? Colors.transparent : color.withValues(alpha: 1.0)
      ..blendMode = isEraser ? BlendMode.clear : BlendMode.srcOver;
    paintSquareBrush(canvas, canvasPoints, width, paint);
    return;
  }
  if (isShape && canvasPoints.length < 3) return;
  final paint = Paint()
    ..color = isEraser ? Colors.transparent : color.withValues(alpha: 1.0)
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..style = isShape ? PaintingStyle.fill : PaintingStyle.stroke;
  if (isEraser) {
    paint.blendMode = BlendMode.clear;
  }
  final path = Path()..moveTo(canvasPoints[0].dx, canvasPoints[0].dy);
  if (canvasPoints.length == 1) {
    path.lineTo(canvasPoints[0].dx, canvasPoints[0].dy);
  }
  for (var i = 1; i < canvasPoints.length; i++) {
    path.lineTo(canvasPoints[i].dx, canvasPoints[i].dy);
  }
  if (isShape) {
    path.close();
  }
  canvas.drawPath(path, paint);
}

// 渲染区域画布单条笔画或闭合多边形
void paintAreaRegionStroke(
  Canvas canvas, {
  required List<Offset> points,
  required double widthRatio,
  required bool isEraser,
  required bool isShape,
  required bool isSquare,
  required Color color,
  required SquareImageBounds imageBounds,
  double minBrushRatio = 0.004,
  double maxBrushRatio = 0.08,
}) {
  if (points.isEmpty ||
      !isValidSquareImageBounds(imageBounds) ||
      !widthRatio.isFinite ||
      widthRatio <= 0) {
    return;
  }
  final screenPoints = <Offset>[];
  for (final p in points) {
    if (!p.dx.isFinite || !p.dy.isFinite) continue;
    final sx = imageBounds.offsetX + p.dx * imageBounds.width;
    final sy = imageBounds.offsetY + p.dy * imageBounds.height;
    if (sx.isFinite && sy.isFinite) {
      screenPoints.add(Offset(sx, sy));
    }
  }
  if (screenPoints.isEmpty) return;

  Paint buildPaint(
    PaintingStyle style, {
    double? strokeWidth,
    StrokeCap? strokeCap,
  }) {
    final paint = Paint()
      ..style = style
      ..isAntiAlias = true;
    if (isEraser) {
      paint.blendMode = BlendMode.clear;
    } else {
      paint.color = color.withValues(alpha: 1.0);
    }
    if (strokeWidth != null) paint.strokeWidth = strokeWidth;
    if (strokeCap != null) paint.strokeCap = strokeCap;
    return paint;
  }

  if (isShape) {
    if (screenPoints.length < 3) return;
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addPolygon(screenPoints, true),
      buildPaint(PaintingStyle.fill),
    );
    return;
  }

  final diameterPx =
      widthRatio.clamp(minBrushRatio, maxBrushRatio) * imageBounds.width;
  if (!diameterPx.isFinite || diameterPx <= 0) return;
  final fillPaint = buildPaint(PaintingStyle.fill);
  if (isSquare) {
    paintSquareBrush(canvas, screenPoints, diameterPx, fillPaint);
    return;
  }

  final radiusPx = diameterPx / 2;
  final bridgePaint = buildPaint(
    PaintingStyle.stroke,
    strokeWidth: diameterPx,
    strokeCap: StrokeCap.round,
  );
  for (var i = 0; i < screenPoints.length; i++) {
    canvas.drawCircle(screenPoints[i], radiusPx, fillPaint);
    if (i > 0) {
      canvas.drawLine(screenPoints[i - 1], screenPoints[i], bridgePaint);
    }
  }
}
