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

const double _sampleSafeCoordLimit = 10.0;
const int _maxStrokeSegmentSteps = 4096;
const double _minPolygonAreaThreshold = 1e-12;

bool _isFiniteOffset(Offset p) => p.dx.isFinite && p.dy.isFinite;

bool _hasFinitePoint(List<Offset> points) => points.any(_isFiniteOffset);

double _computePolygonAbsArea(List<Offset> points) {
  if (points.length < 3) return 0.0;
  final origin = points.first;
  var sum = 0.0;
  for (var i = 0; i < points.length; i++) {
    final a = points[i] - origin;
    final b = points[(i + 1) % points.length] - origin;
    sum += a.dx * b.dy - b.dx * a.dy;
  }
  return sum.abs() * 0.5;
}

bool isPointInParsedStrokes(
  double x,
  double y,
  List<AreaStrokeData> strokes,
) {
  if (!x.isFinite || !y.isFinite || strokes.isEmpty) return false;
  final point = Offset(x, y);
  var isInside = false;
  for (final stroke in strokes) {
    if (stroke.points.isEmpty) continue;
    if (!_isPointOnStroke(point, stroke)) continue;
    isInside = !stroke.isEraser;
  }
  return isInside;
}

bool _isValidForegroundStroke(AreaStrokeData stroke) {
  if (stroke.isEraser || stroke.points.isEmpty) return false;
  final finitePoints =
      stroke.points.where(_isFiniteOffset).toList(growable: false);
  if (!stroke.isShape) return finitePoints.isNotEmpty;
  if (finitePoints.length < 3) return false;
  final area = _computePolygonAbsArea(finitePoints);
  if (area.isFinite) return area > _minPolygonAreaThreshold;
  // 极值坐标导致面积溢出时，回退到安全采样区间再计算有效面积
  final safePoints = _sanitizeFiniteSamplePoints(finitePoints);
  return _computePolygonAbsArea(safePoints) > _minPolygonAreaThreshold;
}

/// 校验笔画列表是否存在未被后置橡皮擦完全擦净的有效区域面积。
bool hasEffectiveAreaStrokes(List<AreaStrokeData> strokes) {
  var lastEraserIndex = -1;
  var hasForeground = false;
  for (var i = 0; i < strokes.length; i++) {
    final stroke = strokes[i];
    if (stroke.points.isEmpty) continue;
    if (stroke.isEraser) {
      if (_hasFinitePoint(stroke.points)) {
        lastEraserIndex = i;
      }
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

List<Offset> _sanitizeFiniteSamplePoints(List<Offset> raw) {
  final points = <Offset>[];
  for (final p in raw) {
    if (!p.dx.isFinite || !p.dy.isFinite) continue;
    points.add(
      Offset(
        p.dx.clamp(-_sampleSafeCoordLimit, _sampleSafeCoordLimit),
        p.dy.clamp(-_sampleSafeCoordLimit, _sampleSafeCoordLimit),
      ),
    );
  }
  return points;
}

bool _hasSurvivingStrokeSample(
  AreaStrokeData stroke,
  List<AreaStrokeData> allStrokes,
) {
  bool hitsRemaining(Offset pt) =>
      isPointInParsedStrokes(pt.dx, pt.dy, allStrokes);

  final points = _sanitizeFiniteSamplePoints(stroke.points);
  if (points.isEmpty) return false;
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
      if (!len.isFinite || len <= 1e-6) continue;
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
    final spanX = maxX - minX;
    final spanY = maxY - minY;
    if (!spanX.isFinite || !spanY.isFinite) return false;
    final gxSteps = (spanX / step).clamp(8.0, 96.0).ceil();
    final gySteps = (spanY / step).clamp(8.0, 96.0).ceil();
    for (var gx = 1; gx < gxSteps; gx++) {
      final x = minX + spanX * (gx / gxSteps);
      for (var gy = 1; gy < gySteps; gy++) {
        final y = minY + spanY * (gy / gySteps);
        final gridPt = Offset(x, y);
        if (_isPointInPolygon(gridPt, points) && hitsRemaining(gridPt)) {
          return true;
        }
      }
    }
    return _hasSurvivingPointAlongLongestEdge(points, hitsRemaining, step);
  }

  final rawRadius =
      stroke.widthRatio.isFinite ? stroke.widthRatio / 2 : _defaultBrushRatio / 2;
  final radius = rawRadius.clamp(_minBrushRatio / 2, _maxBrushRatio / 2);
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
    if (len.isFinite && len > 1e-6) {
      final normal = Offset(-delta.dy / len, delta.dx / len);
      for (final scale in radialScales) {
        final offset = normal * (radius * scale);
        if (hitsRemaining(mid + offset) || hitsRemaining(mid - offset)) {
          return true;
        }
      }
      final count =
          (len / step).clamp(1.0, _maxStrokeSegmentSteps.toDouble()).ceil();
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
    if (len.isFinite && len > longestLen) {
      longestLen = len;
      bestA = a;
      bestB = b;
    }
  }
  if (bestA == null ||
      bestB == null ||
      !longestLen.isFinite ||
      longestLen <= 1e-6) {
    return false;
  }
  final delta = bestB - bestA;
  final normal = Offset(-delta.dy / longestLen, delta.dx / longestLen);
  final tSteps = (longestLen / (step * 0.5)).clamp(16.0, 128.0).ceil();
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
  final List<dynamic> data;
  try {
    final decoded = jsonDecode(json);
    if (decoded is! List) return const [];
    data = decoded;
  } catch (_) {
    return const [];
  }

  final strokes = <AreaStrokeData>[];
  for (final item in data) {
    try {
      final parsed = _parseAreaStrokeItem(item);
      if (parsed != null) {
        strokes.add(parsed);
      }
    } catch (_) {
      // 单条脏笔画仅跳过自身，避免连带清空同组其他合法笔画
    }
  }
  return strokes;
}

AreaStrokeData? _parseAreaStrokeItem(dynamic stroke) {
  if (stroke is Map) {
    final (pointsRaw, isDeltaPacked) = _extractPointsEntry(stroke);
    if (pointsRaw == null) return null;
    final points = _parseStrokePoints(pointsRaw, isDeltaPacked: isDeltaPacked);
    if (points.isEmpty) return null;

    final rawWidthRatio = _safePositiveDouble(stroke['widthRatio']) ??
        _safePositiveDouble(stroke['w']);
    final rawStrokeWidth = _safePositiveDouble(stroke['strokeWidth']);
    final widthRatio = (rawWidthRatio != null
            ? _normalizeWidthRatio(rawWidthRatio)
            : (rawStrokeWidth != null
                ? (rawStrokeWidth / 800.0)
                : _defaultBrushRatio))
        .clamp(_minBrushRatio, _maxBrushRatio);

    return AreaStrokeData(
      points: points,
      widthRatio: widthRatio,
      isEraser: _parseBoolFlag(stroke['isEraser'] ?? stroke['e']),
      isShape: _parseBoolFlag(stroke['isShape'] ?? stroke['s']),
      isSquare: parseSquareBrush(stroke),
    );
  }

  if (stroke is List) {
    final points = _parseStrokePoints(stroke);
    if (points.isEmpty) return null;
    return AreaStrokeData(
      points: points,
      widthRatio: _defaultBrushRatio,
      isEraser: false,
    );
  }
  return null;
}

(List?, bool) _extractPointsEntry(Map stroke) {
  final q = stroke['q'];
  if (q is List) return (q, true);
  final pts = stroke['points'];
  if (pts is List) return (pts, false);
  final p = stroke['p'];
  if (p is List) return (p, false);
  return (null, false);
}

double? _safePositiveDouble(dynamic value) {
  if (value is num) {
    final d = value.toDouble();
    if (d.isFinite && d > 0) return d;
  }
  return null;
}

double? _safeFiniteDouble(dynamic value) {
  if (value is num) {
    final d = value.toDouble();
    if (d.isFinite) return d;
  }
  return null;
}

double _normalizeWidthRatio(double raw) {
  return raw > 1.0 ? raw / 1000.0 : raw;
}

bool _parseBoolFlag(dynamic value) {
  if (value is bool) return value;
  if (value is num) return value.isFinite && value != 0;
  return false;
}

List<Offset> _parseStrokePoints(List raw, {bool isDeltaPacked = false}) {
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

List<Offset> _parseFlatNumericPoints(
  List raw, {
  required bool isDeltaPacked,
}) {
  if (raw.length < 2) return const [];
  final points = <Offset>[];
  double? x;
  double? y;
  for (int i = 0; i + 1 < raw.length; i += 2) {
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

bool _isPointOnStroke(Offset point, AreaStrokeData stroke) {
  if (!_isFiniteOffset(point)) return false;
  final points = stroke.points;
  if (stroke.isShape) {
    final validPoly = points.where(_isFiniteOffset).toList(growable: false);
    return validPoly.length >= 3 && _isPointInPolygon(point, validPoly);
  }
  final rawWidth = (stroke.widthRatio.isFinite && stroke.widthRatio > 0)
      ? stroke.widthRatio
      : _defaultBrushRatio;
  final radius =
      (rawWidth / 2).clamp(_minBrushRatio / 2, _maxBrushRatio / 2);
  if (stroke.isSquare) {
    for (int i = 0; i < points.length; i++) {
      final p = points[i];
      if (_isFiniteOffset(p) && _isPointInSquareSweep(point, p, p, radius)) {
        return true;
      }
      if (i + 1 < points.length &&
          _isPointInSquareSweep(point, p, points[i + 1], radius)) {
        return true;
      }
    }
    return false;
  }

  final radiusSquared = radius * radius;
  for (int i = 0; i < points.length; i++) {
    final p = points[i];
    if (_isFiniteOffset(p)) {
      final dx = point.dx - p.dx;
      final dy = point.dy - p.dy;
      if (dx * dx + dy * dy <= radiusSquared) return true;
    }
    if (i + 1 < points.length &&
        _distanceSquaredToSegment(point, p, points[i + 1]) <= radiusSquared) {
      return true;
    }
  }
  return false;
}

/// 利用切比雪夫距离判定点是否落在轴对齐方形笔刷扫掠带内。
bool _isPointInSquareSweep(Offset p, Offset a, Offset b, double h) {
  if (!_isFiniteOffset(p) ||
      !_isFiniteOffset(a) ||
      !_isFiniteOffset(b) ||
      !h.isFinite ||
      h < 0) {
    return false;
  }
  var lo = 0.0;
  var hi = 1.0;
  for (final (r, d) in [
    (p.dx - a.dx, b.dx - a.dx),
    (p.dy - a.dy, b.dy - a.dy),
  ]) {
    if (!r.isFinite || !d.isFinite) return false;
    if (d.abs() < 1e-12) {
      if (r.abs() > h) return false;
      continue;
    }
    final t1 = (r - h) / d;
    final t2 = (r + h) / d;
    if (!t1.isFinite || !t2.isFinite) return false;
    lo = math.max(lo, math.min(t1, t2));
    hi = math.min(hi, math.max(t1, t2));
    if (lo > hi) return false;
  }
  return true;
}

bool _isPointInPolygon(Offset point, List<Offset> polygon) {
  if (!_isFiniteOffset(point) || polygon.length < 3) return false;
  var inside = false;
  for (int i = 0, j = polygon.length - 1; i < polygon.length; j = i++) {
    final xi = polygon[i].dx;
    final yi = polygon[i].dy;
    final xj = polygon[j].dx;
    final yj = polygon[j].dy;
    if (!xi.isFinite || !yi.isFinite || !xj.isFinite || !yj.isFinite) {
      return false;
    }
    final denom = (yj - yi) == 0 ? 1e-12 : (yj - yi);
    final intersect = ((yi > point.dy) != (yj > point.dy)) &&
        (point.dx < (xj - xi) * (point.dy - yi) / denom + xi);
    if (intersect) inside = !inside;
  }
  return inside;
}

double _distanceSquaredToSegment(Offset p, Offset a, Offset b) {
  if (!_isFiniteOffset(p) || !_isFiniteOffset(a) || !_isFiniteOffset(b)) {
    return double.infinity;
  }
  final ab = b - a;
  final ap = p - a;
  final abLen2 = ab.dx * ab.dx + ab.dy * ab.dy;
  if (!abLen2.isFinite) return double.infinity;
  if (abLen2 <= 1e-12) {
    final d2 = ap.dx * ap.dx + ap.dy * ap.dy;
    return d2.isFinite ? d2 : double.infinity;
  }

  final rawT = (ap.dx * ab.dx + ap.dy * ab.dy) / abLen2;
  if (!rawT.isFinite) return double.infinity;
  final t = rawT.clamp(0.0, 1.0);
  final dx = p.dx - (a.dx + ab.dx * t);
  final dy = p.dy - (a.dy + ab.dy * t);
  final d2 = dx * dx + dy * dy;
  return d2.isFinite ? d2 : double.infinity;
}
