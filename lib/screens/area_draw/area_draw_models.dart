import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../widgets/square_brush.dart';

const double kDefaultAreaBrushRatio = 0.018;
const double kMinAreaBrushRatio = 0.004;
const double kMaxAreaBrushRatio = 0.08;

typedef DrawImageBounds = ({
  double width,
  double height,
  double offsetX,
  double offsetY,
});

/// 区域与爆点绘图工具枚举
enum DrawTool {
  move,
  brush,
  pen,
  eraser,
  circle,
  square,
}

/// 单条笔触或多边形数据模型
class DrawStroke {
  final List<Offset> points;
  final double widthRatio;
  final bool isEraser;
  final bool isShape;
  final int shapeType;
  final Offset? center;
  final bool isSquare;

  const DrawStroke({
    required this.points,
    required this.widthRatio,
    required this.isEraser,
    this.isShape = false,
    this.shapeType = 0,
    this.center,
    this.isSquare = false,
  });
}

/// 多楼层标签绑定模式下的单层草稿状态
class LayerDraft {
  final String name;
  final int colorValue;
  final List<DrawStroke> strokes;
  final List<Object> redoStack;

  const LayerDraft({
    required this.name,
    required this.colorValue,
    required this.strokes,
    this.redoStack = const [],
  });
}

/// 笔触编解码与几何辅助工具
class AreaDrawCodec {
  const AreaDrawCodec._();

  static List<DrawStroke> decodeStrokes(String json) {
    final List<dynamic> data;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List) return const <DrawStroke>[];
      data = decoded;
    } catch (e) {
      debugPrint('Error parsing strokes: $e');
      return const <DrawStroke>[];
    }

    final strokes = <DrawStroke>[];
    for (final item in data) {
      try {
        final parsed = _decodeSingleStroke(item);
        if (parsed != null) {
          strokes.add(parsed);
        }
      } catch (e) {
        // 单条脏笔画仅跳过自身，避免整组有效笔画被连带清空
        debugPrint('Skip malformed stroke: $e');
      }
    }
    return strokes.toList(growable: false);
  }

  static DrawStroke? _decodeSingleStroke(dynamic stroke) {
    if (stroke is Map) {
      final (pointsRaw, isDeltaPacked) = _extractPointsEntry(stroke);
      if (pointsRaw == null) return null;
      final points = _parseStrokePoints(
        pointsRaw,
        isDeltaPacked: isDeltaPacked,
      );
      if (points.isEmpty) return null;

      final rawWidthRatio = _safePositiveDouble(stroke['widthRatio']) ??
          _safePositiveDouble(stroke['w']);
      final rawStrokeWidth = _safePositiveDouble(stroke['strokeWidth']);
      final widthRatio = (rawWidthRatio != null
              ? _normalizeWidthRatio(rawWidthRatio)
              : (rawStrokeWidth != null
                  ? (rawStrokeWidth / 800.0)
                  : kDefaultAreaBrushRatio))
          .clamp(kMinAreaBrushRatio, kMaxAreaBrushRatio);
      final isEraser = _parseBoolFlag(stroke['isEraser'] ?? stroke['e']);
      final isShape = _parseBoolFlag(stroke['isShape'] ?? stroke['s']);
      final rawShapeType = _safeFiniteDouble(stroke['shapeType']);
      final shapeType = rawShapeType?.toInt() ?? 0;
      Offset? center;
      final centerRaw = stroke['center'];
      if (centerRaw is List && centerRaw.length >= 2) {
        final cx = _safeFiniteDouble(centerRaw[0]);
        final cy = _safeFiniteDouble(centerRaw[1]);
        if (cx != null && cy != null) {
          center = Offset(cx, cy);
        }
      }
      return DrawStroke(
        points: points,
        widthRatio: widthRatio,
        isEraser: isEraser,
        isShape: isShape,
        shapeType: shapeType,
        center: center,
        isSquare: parseSquareBrush(stroke),
      );
    }

    if (stroke is List) {
      final points = _parseStrokePoints(stroke);
      if (points.isEmpty) return null;
      return DrawStroke(
        points: points,
        widthRatio: kDefaultAreaBrushRatio,
        isEraser: false,
      );
    }
    return null;
  }

  static String encodeStrokes(List<DrawStroke> strokes) {
    final data = <Map<String, dynamic>>[];
    for (final stroke in strokes) {
      final validPoints = stroke.points
          .where((p) => p.dx.isFinite && p.dy.isFinite)
          .map((p) => [p.dx, p.dy])
          .toList(growable: false);
      if (validPoints.isEmpty) continue;

      final widthRatio = (stroke.widthRatio.isFinite && stroke.widthRatio > 0)
          ? stroke.widthRatio.clamp(kMinAreaBrushRatio, kMaxAreaBrushRatio)
          : kDefaultAreaBrushRatio;
      final center = stroke.center;
      final hasFiniteCenter =
          center != null && center.dx.isFinite && center.dy.isFinite;
      data.add(<String, dynamic>{
        'points': validPoints,
        'widthRatio': widthRatio,
        'strokeWidth': (widthRatio * 800.0).clamp(4.0, 64.0),
        'isEraser': stroke.isEraser,
        if (stroke.isSquare) 'brushShape': 1,
        if (stroke.isShape) 'isShape': true,
        if (stroke.shapeType > 0) 'shapeType': stroke.shapeType,
        if (hasFiniteCenter) 'center': [center.dx, center.dy],
      });
    }
    return jsonEncode(data);
  }

  static DrawStroke cloneStroke(DrawStroke stroke) {
    return DrawStroke(
      points: List<Offset>.from(stroke.points),
      widthRatio: stroke.widthRatio,
      isEraser: stroke.isEraser,
      isShape: stroke.isShape,
      shapeType: stroke.shapeType,
      center: stroke.center,
      isSquare: stroke.isSquare,
    );
  }

  static List<DrawStroke> cloneStrokes(List<DrawStroke> source) {
    return source.map(cloneStroke).toList(growable: true);
  }

  static List<Object> cloneRedoStack(List<Object> source) {
    return source
        .map<Object>((item) => item is DrawStroke ? cloneStroke(item) : item)
        .toList(growable: true);
  }

  static DrawImageBounds computeImageBounds(
    double containerWidth,
    double containerHeight,
  ) {
    if (containerWidth <= 0 || containerHeight <= 0) {
      return (width: 0.0, height: 0.0, offsetX: 0.0, offsetY: 0.0);
    }
    const double imageAspectRatio = 1.0;
    final double containerAspectRatio = containerWidth / containerHeight;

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

  static List<Offset> generateCirclePoints(
    Offset center,
    double radius,
    int segments,
  ) {
    final points = <Offset>[];
    for (var i = 0; i <= segments; i++) {
      final angle = (i / segments) * 2 * math.pi;
      final x = (center.dx + radius * math.cos(angle)).clamp(0.0, 1.0);
      final y = (center.dy + radius * math.sin(angle)).clamp(0.0, 1.0);
      points.add(Offset(x, y));
    }
    return points;
  }

  static List<Offset> generateSquarePoints(Offset center, double halfSize) {
    final left = (center.dx - halfSize).clamp(0.0, 1.0);
    final right = (center.dx + halfSize).clamp(0.0, 1.0);
    final top = (center.dy - halfSize).clamp(0.0, 1.0);
    final bottom = (center.dy + halfSize).clamp(0.0, 1.0);
    return [
      Offset(left, top),
      Offset(right, top),
      Offset(right, bottom),
      Offset(left, bottom),
      Offset(left, top),
    ];
  }

  static Offset computePolygonCenter(List<Offset> points) {
    final finite =
        points.where((p) => p.dx.isFinite && p.dy.isFinite).toList();
    if (finite.isEmpty) return const Offset(0.5, 0.5);
    var minX = finite.first.dx;
    var maxX = finite.first.dx;
    var minY = finite.first.dy;
    var maxY = finite.first.dy;
    for (final p in finite) {
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    return Offset((minX + maxX) / 2, (minY + maxY) / 2);
  }

  static (List?, bool) _extractPointsEntry(Map stroke) {
    final q = stroke['q'];
    if (q is List) return (q, true);
    final pts = stroke['points'];
    if (pts is List) return (pts, false);
    final p = stroke['p'];
    if (p is List) return (p, false);
    return (null, false);
  }

  static double? _safePositiveDouble(dynamic value) {
    if (value is num) {
      final d = value.toDouble();
      if (d.isFinite && d > 0) return d;
    }
    return null;
  }

  static double? _safeFiniteDouble(dynamic value) {
    if (value is num) {
      final d = value.toDouble();
      if (d.isFinite) return d;
    }
    return null;
  }

  static double _normalizeWidthRatio(double raw) {
    return raw > 1.0 ? raw / 1000.0 : raw;
  }

  static bool _parseBoolFlag(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value.isFinite && value != 0;
    return false;
  }

  static List<Offset> _parseStrokePoints(List raw,
      {bool isDeltaPacked = false}) {
    if (raw.isEmpty) return const [];
    final hasStructured = raw.any((e) => e is Map || e is List);
    if (!hasStructured && raw.any((e) => e is num)) {
      return _parseFlatNumericPoints(raw, isDeltaPacked: isDeltaPacked);
    }

    final points = <Offset>[];
    for (final p in raw) {
      if (p is Map) {
        final x = _safeFiniteDouble(p['x']);
        final y = _safeFiniteDouble(p['y']);
        if (x != null && y != null) {
          points.add(Offset(x, y));
        }
        continue;
      }
      if (p is List && p.length >= 2) {
        final x = _safeFiniteDouble(p[0]);
        final y = _safeFiniteDouble(p[1]);
        if (x != null && y != null) {
          points.add(Offset(x, y));
        }
      }
    }
    return points;
  }

  static List<Offset> _parseFlatNumericPoints(
    List raw, {
    required bool isDeltaPacked,
  }) {
    if (raw.length < 2) return const [];
    final points = <Offset>[];
    double? x;
    double? y;
    for (var i = 0; i + 1 < raw.length; i += 2) {
      final xVal = _safeFiniteDouble(raw[i]);
      final yVal = _safeFiniteDouble(raw[i + 1]);
      if (xVal == null || yVal == null) continue;

      if (isDeltaPacked) {
        final dx = xVal / 1000.0;
        final dy = yVal / 1000.0;
        if (!dx.isFinite || !dy.isFinite) continue;
        final nextX = x == null ? dx : x + dx;
        final nextY = y == null ? dy : y + dy;
        if (!nextX.isFinite || !nextY.isFinite) continue;
        x = nextX;
        y = nextY;
        points.add(Offset(x, y));
      } else {
        var px = xVal;
        var py = yVal;
        if (px > 1.0 || py > 1.0) {
          px /= 1000.0;
          py /= 1000.0;
        }
        if (!px.isFinite || !py.isFinite) continue;
        points.add(Offset(px, py));
      }
    }
    return points;
  }
}
