import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import '../../widgets/square_brush.dart';

const double _defaultBrushRatio = 0.018;
const double _minBrushRatio = 0.004;
const double _maxBrushRatio = 0.08;

class AreaStrokeData {
  final List<Offset> points;
  final double widthRatio;
  final bool isEraser;
  final bool isShape;
  final bool isSquare;

  const AreaStrokeData({
    required this.points,
    required this.widthRatio,
    required this.isEraser,
    this.isShape = false,
    this.isSquare = false,
  });
}

/// 按笔画顺序覆盖判断点位是否落在区域内（橡皮擦命中会移出区域）。
bool isPointInAreaJson(double x, double y, String strokesJson) {
  return isPointInParsedStrokes(x, y, parseAreaStrokes(strokesJson));
}

bool isPointInParsedStrokes(
  double x,
  double y,
  List<AreaStrokeData> strokes,
) {
  if (strokes.isEmpty) return false;
  final point = Offset(x, y);
  var isInside = false;
  for (final stroke in strokes) {
    if (stroke.points.isEmpty) continue;
    if (!_isPointOnStroke(point, stroke)) continue;
    isInside = !stroke.isEraser;
  }
  return isInside;
}

bool _isValidForegroundStroke(AreaStrokeData stroke) =>
    !stroke.isEraser &&
    stroke.points.isNotEmpty &&
    (!stroke.isShape || stroke.points.length >= 3);

/// 校验笔画列表是否存在未被后置橡皮擦完全擦净的有效区域面积。
bool hasEffectiveAreaStrokes(List<AreaStrokeData> strokes) {
  var lastEraserIndex = -1;
  var hasForeground = false;
  for (var i = 0; i < strokes.length; i++) {
    final stroke = strokes[i];
    if (stroke.points.isEmpty) continue;
    if (stroke.isEraser) {
      lastEraserIndex = i;
    } else if (_isValidForegroundStroke(stroke)) {
      hasForeground = true;
    }
  }
  if (!hasForeground) return false;
  if (lastEraserIndex == -1) return true;

  for (var i = lastEraserIndex + 1; i < strokes.length; i++) {
    if (_isValidForegroundStroke(strokes[i])) {
      return true;
    }
  }

  for (var i = 0; i < lastEraserIndex; i++) {
    final stroke = strokes[i];
    if (!_isValidForegroundStroke(stroke)) continue;
    if (_hasSurvivingStrokeSample(stroke, strokes)) {
      return true;
    }
  }
  return false;
}

bool _hasSurvivingStrokeSample(
  AreaStrokeData stroke,
  List<AreaStrokeData> allStrokes,
) {
  bool hitsRemaining(Offset pt) =>
      isPointInParsedStrokes(pt.dx, pt.dy, allStrokes);

  final points = stroke.points;
  if (stroke.isShape) {
    if (points.length < 3) return false;
    var sumX = 0.0;
    var sumY = 0.0;
    var minX = points.first.dx;
    var maxX = points.first.dx;
    var minY = points.first.dy;
    var maxY = points.first.dy;
    for (final p in points) {
      sumX += p.dx;
      sumY += p.dy;
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    final centroid = Offset(sumX / points.length, sumY / points.length);
    final bboxCenter = Offset((minX + maxX) / 2, (minY + maxY) / 2);
    if (hitsRemaining(centroid) || hitsRemaining(bboxCenter)) {
      return true;
    }
    const insetRatios = <double>[0.01, 0.05, 0.15, 0.35, 0.65];
    for (final vertex in points) {
      for (final t in insetRatios) {
        final sample = Offset.lerp(vertex, centroid, t)!;
        if (hitsRemaining(sample)) return true;
      }
    }
    const edgeTs = <double>[0.25, 0.5, 0.75];
    const normalOffsets = <double>[2e-4, 2e-3, 1e-2];
    for (var i = 0; i < points.length; i++) {
      final a = points[i];
      final b = points[(i + 1) % points.length];
      final delta = b - a;
      final len = delta.distance;
      if (len <= 1e-6) continue;
      final normal = Offset(-delta.dy / len, delta.dx / len);
      for (final t in edgeTs) {
        final edgePt = Offset.lerp(a, b, t)!;
        for (final eps in normalOffsets) {
          final innerA = edgePt + normal * eps;
          if (_isPointInPolygon(innerA, points) && hitsRemaining(innerA)) {
            return true;
          }
          final innerB = edgePt - normal * eps;
          if (_isPointInPolygon(innerB, points) && hitsRemaining(innerB)) {
            return true;
          }
        }
      }
    }
    const step = 0.008;
    final gxSteps = ((maxX - minX) / step).ceil().clamp(8, 96);
    final gySteps = ((maxY - minY) / step).ceil().clamp(8, 96);
    for (var gx = 1; gx < gxSteps; gx++) {
      final x = minX + (maxX - minX) * (gx / gxSteps);
      for (var gy = 1; gy < gySteps; gy++) {
        final y = minY + (maxY - minY) * (gy / gySteps);
        final gridPt = Offset(x, y);
        if (_isPointInPolygon(gridPt, points) && hitsRemaining(gridPt)) {
          return true;
        }
      }
    }
    return _hasSurvivingPointAlongLongestEdge(points, hitsRemaining, step);
  }

  final radius =
      (stroke.widthRatio / 2).clamp(_minBrushRatio / 2, _maxBrushRatio / 2);
  final diag = stroke.isSquare ? 1.0 : 0.70710678;
  final directions = <Offset>[
    const Offset(1, 0),
    const Offset(-1, 0),
    const Offset(0, 1),
    const Offset(0, -1),
    Offset(diag, diag),
    Offset(diag, -diag),
    Offset(-diag, diag),
    Offset(-diag, -diag),
  ];
  const radialScales = <double>[0.45, 0.85];

  bool testCenterAndHalos(Offset center) {
    if (hitsRemaining(center)) return true;
    for (final scale in radialScales) {
      final r = radius * scale;
      for (final dir in directions) {
        if (hitsRemaining(
            Offset(center.dx + dir.dx * r, center.dy + dir.dy * r))) {
          return true;
        }
      }
    }
    return false;
  }

  if (points.length == 1) {
    return testCenterAndHalos(points.first);
  }

  final step = math.max(radius * 0.45, 0.004);
  var lastHaloCenter = points.first;
  if (testCenterAndHalos(lastHaloCenter)) return true;

  for (var i = 0; i < points.length - 1; i++) {
    final a = points[i];
    final b = points[i + 1];
    final mid = Offset((a.dx + b.dx) / 2, (a.dy + b.dy) / 2);
    if (hitsRemaining(mid) || hitsRemaining(b)) return true;

    final delta = b - a;
    final len = delta.distance;
    if (len > 1e-6) {
      final normal = Offset(-delta.dy / len, delta.dx / len);
      for (final scale in radialScales) {
        final offset = normal * (radius * scale);
        if (hitsRemaining(mid + offset) || hitsRemaining(mid - offset)) {
          return true;
        }
      }
      final count = (len / step).ceil();
      for (var k = 1; k <= count; k++) {
        final pt = Offset.lerp(a, b, k / count)!;
        if ((pt - lastHaloCenter).distance >= step) {
          lastHaloCenter = pt;
          if (testCenterAndHalos(pt)) return true;
        }
      }
    }
  }
  return testCenterAndHalos(points.last);
}

bool _hasSurvivingPointAlongLongestEdge(
  List<Offset> points,
  bool Function(Offset pt) hitsRemaining,
  double step,
) {
  Offset? bestA;
  Offset? bestB;
  var longestLen = 0.0;
  for (var i = 0; i < points.length; i++) {
    final a = points[i];
    final b = points[(i + 1) % points.length];
    final len = (b - a).distance;
    if (len > longestLen) {
      longestLen = len;
      bestA = a;
      bestB = b;
    }
  }
  if (bestA == null || bestB == null || longestLen <= 1e-6) return false;
  final delta = bestB - bestA;
  final normal = Offset(-delta.dy / longestLen, delta.dx / longestLen);
  final tSteps = (longestLen / (step * 0.5)).ceil().clamp(16, 128);
  // 沿最长边切向与法向加密微偏采样，消除极细斜长多边形在轴对齐网格下的假阴性
  const fineOffsets = <double>[5e-5, 2e-4, 5e-4, 1e-3, 2.5e-3, 5e-3, 1e-2];
  for (var k = 1; k < tSteps; k++) {
    final edgePt = Offset.lerp(bestA, bestB, k / tSteps)!;
    for (final eps in fineOffsets) {
      final ptA = edgePt + normal * eps;
      if (_isPointInPolygon(ptA, points) && hitsRemaining(ptA)) return true;
      final ptB = edgePt - normal * eps;
      if (_isPointInPolygon(ptB, points) && hitsRemaining(ptB)) return true;
    }
  }
  return false;
}

List<AreaStrokeData> parseAreaStrokes(String json) {
  try {
    final data = jsonDecode(json) as List;
    return data.map((stroke) {
      if (stroke is Map) {
        final pointsRaw = (stroke['q'] as List?) ??
            (stroke['points'] as List?) ??
            (stroke['p'] as List?) ??
            const [];
        final rawWidthRatio =
            ((stroke['widthRatio'] as num?) ?? (stroke['w'] as num?))
                ?.toDouble();
        final rawStrokeWidth = (stroke['strokeWidth'] as num?)?.toDouble();
        final widthRatio = (rawWidthRatio != null
                ? _normalizeWidthRatio(rawWidthRatio)
                : (rawStrokeWidth != null
                    ? (rawStrokeWidth / 800.0)
                    : _defaultBrushRatio))
            .clamp(_minBrushRatio, _maxBrushRatio);
        return AreaStrokeData(
          points: _parseStrokePoints(
            pointsRaw,
            isDeltaPacked: stroke['q'] != null,
          ),
          widthRatio: widthRatio,
          isEraser: _parseBoolFlag(stroke['isEraser'] ?? stroke['e']),
          isShape: _parseBoolFlag(stroke['isShape'] ?? stroke['s']),
          isSquare: parseSquareBrush(stroke),
        );
      }

      final points =
          stroke is List ? _parseStrokePoints(stroke) : const <Offset>[];
      return AreaStrokeData(
        points: points,
        widthRatio: _defaultBrushRatio,
        isEraser: false,
      );
    }).toList();
  } catch (_) {
    return const [];
  }
}

double _normalizeWidthRatio(double? raw) {
  if (raw == null) return _defaultBrushRatio;
  return raw > 1.0 ? raw / 1000.0 : raw;
}

bool _parseBoolFlag(dynamic value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  return false;
}

List<Offset> _parseStrokePoints(List raw, {bool isDeltaPacked = false}) {
  if (raw.isEmpty) return const [];
  if (raw.first is num) {
    return _parseFlatNumericPoints(raw, isDeltaPacked: isDeltaPacked);
  }

  return raw
      .map((p) {
        if (p is Map && p['x'] is num && p['y'] is num) {
          return Offset(
            (p['x'] as num).toDouble(),
            (p['y'] as num).toDouble(),
          );
        }
        if (p is List && p.length >= 2 && p[0] is num && p[1] is num) {
          return Offset(
            (p[0] as num).toDouble(),
            (p[1] as num).toDouble(),
          );
        }
        return null;
      })
      .whereType<Offset>()
      .toList();
}

List<Offset> _parseFlatNumericPoints(
  List raw, {
  required bool isDeltaPacked,
}) {
  if (raw.length < 2) return const [];
  final points = <Offset>[];
  double? x;
  double? y;
  for (int i = 0; i + 1 < raw.length; i += 2) {
    final xRaw = raw[i];
    final yRaw = raw[i + 1];
    if (xRaw is! num || yRaw is! num) continue;

    if (isDeltaPacked) {
      final dx = xRaw.toDouble() / 1000.0;
      final dy = yRaw.toDouble() / 1000.0;
      if (x == null || y == null) {
        x = dx;
        y = dy;
      } else {
        x += dx;
        y += dy;
      }
    } else {
      x = xRaw.toDouble();
      y = yRaw.toDouble();
      if (x > 1.0 || y > 1.0) {
        x /= 1000.0;
        y /= 1000.0;
      }
    }

    points.add(Offset(x, y));
  }
  return points;
}

bool _isPointOnStroke(Offset point, AreaStrokeData stroke) {
  final points = stroke.points;
  if (stroke.isShape) {
    return points.length >= 3 && _isPointInPolygon(point, points);
  }
  final radius =
      (stroke.widthRatio / 2).clamp(_minBrushRatio / 2, _maxBrushRatio / 2);
  if (stroke.isSquare) {
    if (points.length == 1) {
      return _isPointInSquareSweep(point, points.first, points.first, radius);
    }
    for (int i = 0; i < points.length - 1; i++) {
      if (_isPointInSquareSweep(point, points[i], points[i + 1], radius)) {
        return true;
      }
    }
    return false;
  }

  final radiusSquared = radius * radius;
  if (points.length == 1) {
    final dx = point.dx - points.first.dx;
    final dy = point.dy - points.first.dy;
    return dx * dx + dy * dy <= radiusSquared;
  }

  for (int i = 0; i < points.length - 1; i++) {
    if (_distanceSquaredToSegment(point, points[i], points[i + 1]) <=
        radiusSquared) {
      return true;
    }
  }
  return false;
}

/// 利用切比雪夫距离判定点是否落在轴对齐方形笔刷扫掠带内。
bool _isPointInSquareSweep(Offset p, Offset a, Offset b, double h) {
  var lo = 0.0;
  var hi = 1.0;
  for (final (r, d) in [
    (p.dx - a.dx, b.dx - a.dx),
    (p.dy - a.dy, b.dy - a.dy),
  ]) {
    if (d.abs() < 1e-12) {
      if (r.abs() > h) return false;
      continue;
    }
    final t1 = (r - h) / d;
    final t2 = (r + h) / d;
    lo = math.max(lo, math.min(t1, t2));
    hi = math.min(hi, math.max(t1, t2));
    if (lo > hi) return false;
  }
  return true;
}

bool _isPointInPolygon(Offset point, List<Offset> polygon) {
  var inside = false;
  for (int i = 0, j = polygon.length - 1; i < polygon.length; j = i++) {
    final xi = polygon[i].dx;
    final yi = polygon[i].dy;
    final xj = polygon[j].dx;
    final yj = polygon[j].dy;
    final denom = (yj - yi) == 0 ? 1e-12 : (yj - yi);
    final intersect = ((yi > point.dy) != (yj > point.dy)) &&
        (point.dx < (xj - xi) * (point.dy - yi) / denom + xi);
    if (intersect) inside = !inside;
  }
  return inside;
}

double _distanceSquaredToSegment(Offset p, Offset a, Offset b) {
  final ab = b - a;
  final ap = p - a;
  final abLen2 = ab.dx * ab.dx + ab.dy * ab.dy;
  if (abLen2 <= 1e-12) {
    return ap.dx * ap.dx + ap.dy * ap.dy;
  }

  final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / abLen2).clamp(0.0, 1.0);
  final dx = p.dx - (a.dx + ab.dx * t);
  final dy = p.dy - (a.dy + ab.dy * t);
  return dx * dx + dy * dy;
}
