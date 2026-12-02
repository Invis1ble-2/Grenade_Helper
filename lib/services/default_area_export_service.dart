import 'dart:convert';
import 'dart:math' as math;

import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../widgets/square_brush.dart';
import 'area/area_geometry.dart';

class DefaultAreaExportService {
  const DefaultAreaExportService();

  Future<String> exportCurrentMapDefaultAreaPresets({
    required GameMap map,
    required Isar isar,
  }) async {
    await map.layers.load();
    final layers = map.layers.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    final layerById = {for (final layer in layers) layer.id: layer};

    final areaTags = await isar.tags
        .filter()
        .mapIdEqualTo(map.id)
        .dimensionEqualTo(TagDimension.area)
        .isSystemEqualTo(true)
        .sortBySortOrder()
        .findAll();

    final mapKey = _resolveMapKey(map);
    if (areaTags.isEmpty) {
      return _buildEmptyTemplate(mapKey);
    }

    final tagById = {for (final tag in areaTags) tag.id: tag};
    final allAreas =
        await isar.mapAreas.filter().mapIdEqualTo(map.id).findAll();
    final deduped = <String, MapArea>{};

    for (final area in allAreas) {
      final layerId = area.layerId;
      if (!tagById.containsKey(area.tagId) ||
          layerId == null ||
          !layerById.containsKey(layerId) ||
          !_hasValidStrokes(area.strokes)) {
        continue;
      }

      final key = '${area.tagId}_$layerId';
      final previous = deduped[key];
      if (previous == null || _isAreaNewer(area, previous)) {
        deduped[key] = area;
      }
    }

    if (deduped.isEmpty) {
      return _buildEmptyTemplate(mapKey);
    }

    final areasByLayer = <int, List<MapArea>>{};
    for (final area in deduped.values) {
      areasByLayer.putIfAbsent(area.layerId!, () => []).add(area);
    }
    for (final entry in areasByLayer.entries) {
      entry.value.sort((a, b) {
        final t1 = tagById[a.tagId]?.sortOrder ?? 0;
        final t2 = tagById[b.tagId]?.sortOrder ?? 0;
        if (t1 != t2) return t1.compareTo(t2);
        return a.name.compareTo(b.name);
      });
    }

    final mergedByTagKey = <String, _MergedTagExport>{};
    for (final layer in layers) {
      final layerAreas = areasByLayer[layer.id];
      if (layerAreas == null || layerAreas.isEmpty) continue;
      final floorKey = _extractFileName(layer.assetPath);
      for (final area in layerAreas) {
        final tag = tagById[area.tagId];
        if (tag == null) continue;
        final tagKey = tag.name.trim().toLowerCase();
        final merged = mergedByTagKey.putIfAbsent(
          tagKey,
          () => _MergedTagExport(name: tag.name, colorValue: tag.colorValue),
        );
        merged.bundles.add(_LayerAreaBundle(floorKey: floorKey, area: area));
      }
    }

    final sb = StringBuffer();
    _writePresetTemplateHeader(sb, mapKey);
    if (mergedByTagKey.isEmpty) {
      sb.writeln('    // 当前地图暂无可导出的默认区域数据');
    } else {
      sb.writeln("    '_merged': [");
      final emittedKeys = <String>{};
      for (final tag in areaTags) {
        final tagKey = tag.name.trim().toLowerCase();
        if (!emittedKeys.add(tagKey)) continue;
        final merged = mergedByTagKey[tagKey];
        if (merged == null || merged.bundles.isEmpty) continue;

        final bundles = merged.bundles;
        sb.writeln('      BuiltinAreaPreset(');
        sb.writeln("        name: '${_escapeDartString(merged.name)}',");
        sb.writeln('        colorValue: ${_toHexColor(merged.colorValue)},');

        if (bundles.length == 1) {
          final bundle = bundles.first;
          final compactStrokes = _compactStrokesJson(bundle.area.strokes);
          if (bundle.floorKey.isNotEmpty) {
            sb.writeln(
                "        floorKey: '${_escapeDartString(bundle.floorKey)}',");
          }
          sb.writeln("        strokesJson: r'''$compactStrokes''',");
        } else {
          final floorStrokesMap = <String, dynamic>{};
          String? fallbackStrokes;
          for (final bundle in bundles) {
            final compactStrokes = _compactStrokesJson(bundle.area.strokes);
            fallbackStrokes ??= compactStrokes;
            if (bundle.floorKey.trim().isEmpty) continue;
            try {
              floorStrokesMap[bundle.floorKey] = jsonDecode(compactStrokes);
            } catch (_) {
              floorStrokesMap[bundle.floorKey] = compactStrokes;
            }
          }
          if (floorStrokesMap.isNotEmpty) {
            sb.writeln(
                "        floorStrokesJson: r'''${jsonEncode(floorStrokesMap)}''',");
          } else if (fallbackStrokes != null) {
            sb.writeln("        strokesJson: r'''$fallbackStrokes''',");
          }
        }
        sb.writeln('      ),');
      }
      sb.writeln('    ],');
    }

    sb.writeln('  },');
    sb.writeln('};');
    return sb.toString();
  }

  void _writePresetTemplateHeader(StringBuffer sb, String mapKey) {
    sb.writeln('class BuiltinAreaPreset {');
    sb.writeln('  final String name;');
    sb.writeln('  final int colorValue;');
    sb.writeln('  final String? floorKey;');
    sb.writeln('  final String? strokesJson;');
    sb.writeln('  final String? floorStrokesJson;');
    sb.writeln();
    sb.writeln('  const BuiltinAreaPreset({');
    sb.writeln('    required this.name,');
    sb.writeln('    required this.colorValue,');
    sb.writeln('    this.floorKey,');
    sb.writeln('    this.strokesJson,');
    sb.writeln('    this.floorStrokesJson,');
    sb.writeln('  });');
    sb.writeln('}');
    sb.writeln();
    sb.writeln(
        'const Map<String, Map<String, List<BuiltinAreaPreset>>> builtinAreaRegionPresets = {');
    sb.writeln("  '${_escapeDartString(mapKey)}': {");
  }

  String _buildEmptyTemplate(String mapKey) {
    final sb = StringBuffer();
    _writePresetTemplateHeader(sb, mapKey);
    sb.writeln('    // 当前地图暂无可导出的默认区域数据');
    sb.writeln('  },');
    sb.writeln('};');
    return sb.toString();
  }

  bool _isAreaNewer(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return true;
    if (a.updatedAt.isBefore(b.updatedAt)) return false;
    if (a.createdAt.isAfter(b.createdAt)) return true;
    if (a.createdAt.isBefore(b.createdAt)) return false;
    return a.id > b.id;
  }

  bool _hasValidStrokes(String strokesJson) {
    if (!hasEffectiveAreaStrokes(parseAreaStrokes(strokesJson))) {
      return false;
    }
    final compacted = _compactStrokesJson(strokesJson);
    if (compacted == '[]') return false;
    return hasEffectiveAreaStrokes(parseAreaStrokes(compacted));
  }

  String _compactStrokesJson(String rawJson) {
    try {
      final strokes = _parseStrokes(rawJson);
      if (strokes.isEmpty) return '[]';

      final compact = <Map<String, dynamic>>[];
      for (final stroke in strokes) {
        try {
          if (stroke.isShape && stroke.points.length < 3) continue;
          final simplified = stroke.isShape
              ? stroke.points
              : _simplifyStrokePoints(stroke.points, stroke.widthRatio);
          if (simplified.isEmpty) continue;

          final points = <List<double>>[];
          List<double>? lastPoint;
          for (final p in simplified) {
            if (!p.x.isFinite || !p.y.isFinite) continue;
            final current = [_roundTo(p.x, 3), _roundTo(p.y, 3)];
            if (lastPoint != null &&
                lastPoint[0] == current[0] &&
                lastPoint[1] == current[1]) {
              continue;
            }
            points.add(current);
            lastPoint = current;
          }
          if (points.isEmpty) continue;
          if (stroke.isShape && points.length < 3) continue;

          final packed = _packQuantizedDelta(points);
          if (packed.isEmpty) continue;

          final entry = <String, dynamic>{'q': packed};
          if ((stroke.widthRatio - _defaultBrushRatio).abs() > 1e-4) {
            entry['w'] = (stroke.widthRatio * _quantizeScale).round();
          }
          if (stroke.isEraser) entry['e'] = 1;
          if (stroke.isShape) entry['s'] = 1;
          if (stroke.isSquare) entry['b'] = 1;
          compact.add(entry);
        } catch (_) {
          continue;
        }
      }

      if (compact.isEmpty) return '[]';
      return jsonEncode(compact);
    } catch (_) {
      return '[]';
    }
  }

  List<_ExportStroke> _parseStrokes(String json) {
    final data = jsonDecode(json);
    if (data is! List) return const [];

    final result = <_ExportStroke>[];
    for (final stroke in data) {
      if (stroke is Map) {
        final points = _parseStrokePoints(stroke);
        if (points.isEmpty) continue;
        result.add(
          _ExportStroke(
            points: points,
            widthRatio: _parseWidthRatio(stroke),
            isEraser: _parseBoolFlag(stroke['isEraser'] ?? stroke['e']),
            isShape: _parseBoolFlag(stroke['isShape'] ?? stroke['s']),
            isSquare: parseSquareBrush(stroke),
          ),
        );
        continue;
      }

      // 兼容旧格式：笔画条目直接存储点位数组。
      if (stroke is List) {
        final points = _parsePoints(stroke);
        if (points.isEmpty) continue;
        result.add(
          _ExportStroke(
            points: points,
            widthRatio: _defaultBrushRatio,
            isEraser: false,
          ),
        );
      }
    }
    return result;
  }

  List<_Pt> _parseStrokePoints(Map stroke) {
    final qRaw = stroke['q'];
    if (qRaw is List) {
      final decoded = _decodeQuantizedDelta(qRaw);
      if (decoded.isNotEmpty) return decoded;
    }

    final pointsRaw = stroke['points'] ?? stroke['p'];
    if (pointsRaw is! List) return const [];
    return _parsePoints(pointsRaw);
  }

  double _parseWidthRatio(Map stroke) {
    final raw = (stroke['widthRatio'] as num?) ?? (stroke['w'] as num?);
    if (raw != null) {
      final value = raw.toDouble();
      if (value.isFinite) {
        final normalized = value > 1.0 ? value / _quantizeScale : value;
        return normalized.clamp(_minBrushRatio, _maxBrushRatio);
      }
    }
    final rawStrokeWidth = (stroke['strokeWidth'] as num?)?.toDouble();
    if (rawStrokeWidth != null && rawStrokeWidth.isFinite) {
      return (rawStrokeWidth / 800.0).clamp(_minBrushRatio, _maxBrushRatio);
    }
    return _defaultBrushRatio;
  }

  bool _parseBoolFlag(dynamic raw) {
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    return false;
  }

  List<_Pt> _parsePoints(List pointsRaw) {
    if (pointsRaw.length >= 2 && pointsRaw.first is num) {
      final points = <_Pt>[];
      for (int i = 0; i + 1 < pointsRaw.length; i += 2) {
        final xRaw = pointsRaw[i];
        final yRaw = pointsRaw[i + 1];
        if (xRaw is! num || yRaw is! num) continue;
        var x = xRaw.toDouble();
        var y = yRaw.toDouble();
        if (!x.isFinite || !y.isFinite) continue;
        if (x > 1.0 || y > 1.0) {
          x /= _quantizeScale;
          y /= _quantizeScale;
        }
        if (x.isFinite && y.isFinite) {
          points.add(_Pt(x, y));
        }
      }
      return points;
    }

    final points = <_Pt>[];
    for (final p in pointsRaw) {
      if (p is Map && p['x'] is num && p['y'] is num) {
        final x = (p['x'] as num).toDouble();
        final y = (p['y'] as num).toDouble();
        if (x.isFinite && y.isFinite) {
          points.add(_Pt(x, y));
        }
        continue;
      }
      if (p is List && p.length >= 2 && p[0] is num && p[1] is num) {
        final x = (p[0] as num).toDouble();
        final y = (p[1] as num).toDouble();
        if (x.isFinite && y.isFinite) {
          points.add(_Pt(x, y));
        }
      }
    }
    return points;
  }

  List<int> _packQuantizedDelta(List<List<double>> points) {
    if (points.isEmpty) return const [];

    final packed = <int>[];
    int? lastX;
    int? lastY;
    for (final p in points) {
      if (!p[0].isFinite || !p[1].isFinite) continue;
      final qx = (p[0].clamp(0.0, 1.0) * _quantizeScale)
          .round()
          .clamp(0, _quantizeScale);
      final qy = (p[1].clamp(0.0, 1.0) * _quantizeScale)
          .round()
          .clamp(0, _quantizeScale);
      if (lastX == null || lastY == null) {
        packed.add(qx);
        packed.add(qy);
      } else {
        packed.add(qx - lastX);
        packed.add(qy - lastY);
      }
      lastX = qx;
      lastY = qy;
    }
    return packed;
  }

  List<_Pt> _decodeQuantizedDelta(List raw) {
    if (raw.length < 2) return const [];

    final points = <_Pt>[];
    int? x;
    int? y;
    for (int i = 0; i + 1 < raw.length; i += 2) {
      final dxRaw = raw[i];
      final dyRaw = raw[i + 1];
      if (dxRaw is! num || dyRaw is! num) continue;
      final dxDouble = dxRaw.toDouble();
      final dyDouble = dyRaw.toDouble();
      if (!dxDouble.isFinite ||
          !dyDouble.isFinite ||
          dxDouble.abs() > 1e12 ||
          dyDouble.abs() > 1e12) {
        continue;
      }
      final dx = dxDouble.round();
      final dy = dyDouble.round();
      if (x == null || y == null) {
        x = dx;
        y = dy;
      } else {
        x += dx;
        y += dy;
      }
      final ptX = x / _quantizeScale;
      final ptY = y / _quantizeScale;
      if (ptX.isFinite && ptY.isFinite) {
        points.add(_Pt(ptX, ptY));
      }
    }
    return points;
  }

  List<_Pt> _simplifyStrokePoints(List<_Pt> points, double widthRatio) {
    if (points.length <= 2) return points;
    final epsilon = (widthRatio * 0.22).clamp(0.0008, 0.01);
    return _rdp(points, epsilon);
  }

  List<_Pt> _rdp(List<_Pt> points, double epsilon) {
    if (points.length <= 2) return points;

    var index = -1;
    var dmax = 0.0;
    final end = points.length - 1;
    for (var i = 1; i < end; i++) {
      final d = _perpendicularDistance(points[i], points[0], points[end]);
      if (d > dmax) {
        index = i;
        dmax = d;
      }
    }

    if (dmax <= epsilon || index <= 0) {
      return [points.first, points.last];
    }

    final left = _rdp(points.sublist(0, index + 1), epsilon);
    final right = _rdp(points.sublist(index), epsilon);
    return [...left.sublist(0, left.length - 1), ...right];
  }

  double _perpendicularDistance(_Pt p, _Pt a, _Pt b) {
    final dx = b.x - a.x;
    final dy = b.y - a.y;
    final len2 = dx * dx + dy * dy;
    if (!len2.isFinite) return 0.0;
    if (len2 <= 1e-12) {
      final px = p.x - a.x;
      final py = p.y - a.y;
      final dist = math.sqrt(px * px + py * py);
      return dist.isFinite ? dist : 0.0;
    }

    final t = (((p.x - a.x) * dx + (p.y - a.y) * dy) / len2).clamp(0.0, 1.0);
    final ddx = p.x - (a.x + dx * t);
    final ddy = p.y - (a.y + dy * t);
    final dist = math.sqrt(ddx * ddx + ddy * ddy);
    return dist.isFinite ? dist : 0.0;
  }

  double _roundTo(double value, int precision) {
    if (!value.isFinite) return 0.0;
    final f = math.pow(10, precision).toDouble();
    final scaled = value * f;
    if (!scaled.isFinite || scaled.abs() > 1e15) return value;
    return scaled.round() / f;
  }

  String _resolveMapKey(GameMap map) {
    final iconMatch = RegExp(
      r'assets[\\/]+icons[\\/]+(.+?)_icon\.svg$',
      caseSensitive: false,
    ).firstMatch(map.iconPath.trim());

    if (iconMatch != null && iconMatch.groupCount >= 1) {
      final key = iconMatch.group(1)?.trim();
      if (key != null && key.isNotEmpty) {
        return key.toLowerCase();
      }
    }

    final fallback =
        map.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
    return fallback.isNotEmpty ? fallback : 'map_${map.id}';
  }

  String _extractFileName(String path) {
    final normalized = path.trim().replaceAll('\\', '/');
    if (normalized.isEmpty || normalized.endsWith('/')) {
      return '';
    }
    final parts = normalized.split('/');
    return parts.last.trim();
  }

  String _toHexColor(int value) {
    return '0x${value.toRadixString(16).toUpperCase().padLeft(8, '0')}';
  }

  String _escapeDartString(String value) {
    return value.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
  }
}

const double _defaultBrushRatio = 0.018;
const double _minBrushRatio = 0.004;
const double _maxBrushRatio = 0.08;
const int _quantizeScale = 1000;

class _ExportStroke {
  final List<_Pt> points;
  final double widthRatio;
  final bool isEraser;
  final bool isShape;
  final bool isSquare;

  const _ExportStroke({
    required this.points,
    required this.widthRatio,
    required this.isEraser,
    this.isShape = false,
    this.isSquare = false,
  });
}

class _Pt {
  final double x;
  final double y;

  const _Pt(this.x, this.y);
}

class _LayerAreaBundle {
  final String floorKey;
  final MapArea area;

  const _LayerAreaBundle({
    required this.floorKey,
    required this.area,
  });
}

class _MergedTagExport {
  final String name;
  final int colorValue;
  final List<_LayerAreaBundle> bundles;

  _MergedTagExport({
    required this.name,
    required this.colorValue,
  }) : bundles = <_LayerAreaBundle>[];
}
