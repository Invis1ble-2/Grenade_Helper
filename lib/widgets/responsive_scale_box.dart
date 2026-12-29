import 'dart:math' as math;

import 'package:flutter/material.dart';

// 高倍字号缩放辅助扩展
extension ResponsiveTextScaleExt on BuildContext {
  double get effectiveTextScale =>
      math.max(1.0, MediaQuery.textScalerOf(this).scale(1.0));

  double scaledSize(double base, double extraPerScale, {double? max}) {
    final s = effectiveTextScale;
    final raw = s <= 1.0 ? base : base + (s - 1.0) * extraPerScale;
    return max == null ? raw : math.min(max, raw);
  }
}

// 传入折算文字缩放后的有效可用宽度的 LayoutBuilder 封装
class EffectiveWidthBuilder extends StatelessWidget {
  final Widget Function(
    BuildContext context,
    BoxConstraints constraints,
    double effectiveWidth,
    double textScale,
  ) builder;

  const EffectiveWidthBuilder({super.key, required this.builder});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = context.effectiveTextScale;
        return builder(
          context,
          constraints,
          constraints.maxWidth / textScale,
          textScale,
        );
      },
    );
  }
}

// 保守缩小防横溢出的居中/对齐容器
class ScaleDownBox extends StatelessWidget {
  final AlignmentGeometry alignment;
  final Widget child;

  const ScaleDownBox({
    super.key,
    this.alignment = Alignment.centerLeft,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: alignment,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: alignment,
        child: child,
      ),
    );
  }
}
