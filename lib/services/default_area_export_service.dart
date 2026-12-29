import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:isar_community/isar.dart';

import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import 'area/area_geometry.dart';
import 'area_service.dart' show compareMapAreasByRecency;
import 'tag/tag_preset_resolver.dart'
    show extractMapIconKey, extractPathFileName;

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
    final compactedByAreaId = <int, String>{};

    for (final area in allAreas) {
      final layerId = area.layerId;
      if (!tagById.containsKey(area.tagId) ||
          layerId == null ||
          !layerById.containsKey(layerId)) {
        continue;
      }
      final compacted = _compactValidStrokes(area.strokes);
      if (compacted == null) continue;

      final key = '${area.tagId}_$layerId';
      final previous = deduped[key];
      if (previous == null || compareMapAreasByRecency(area, previous) < 0) {
        deduped[key] = area;
        compactedByAreaId[area.id] = compacted;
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
      final floorKey = extractPathFileName(layer.assetPath);
      for (final area in layerAreas) {
        final tag = tagById[area.tagId];
        if (tag == null) continue;
        final tagKey = tag.name.trim().toLowerCase();
        final merged = mergedByTagKey.putIfAbsent(
          tagKey,
          () => _MergedTagExport(name: tag.name, colorValue: tag.colorValue),
        );
        merged.bundles.add(
          _LayerAreaBundle(
            floorKey: floorKey,
            compactStrokes: compactedByAreaId[area.id]!,
          ),
        );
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
          if (bundle.floorKey.isNotEmpty) {
            sb.writeln(
                "        floorKey: '${_escapeDartString(bundle.floorKey)}',");
          }
          sb.writeln("        strokesJson: r'''${bundle.compactStrokes}''',");
        } else {
          final floorStrokesMap = <String, dynamic>{};
          String? fallbackStrokes;
          for (final bundle in bundles) {
            final compactStrokes = bundle.compactStrokes;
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

  String? _compactValidStrokes(String strokesJson) {
    final parsed = parseAreaStrokes(strokesJson);
    if (!hasEffectiveAreaStrokes(parsed)) return null;
    final compacted = _compactParsedStrokes(parsed);
    if (compacted == '[]') return null;
    return hasEffectiveAreaStrokes(parseAreaStrokes(compacted))
        ? compacted
        : null;
  }

  String _compactParsedStrokes(List<AreaStrokeData> strokes) {
    try {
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
            if (!p.dx.isFinite || !p.dy.isFinite) continue;
            final current = [_roundTo(p.dx, 3), _roundTo(p.dy, 3)];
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
          if ((stroke.widthRatio - kDefaultParsedAreaBrushRatio).abs() > 1e-4) {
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

  List<Offset> _simplifyStrokePoints(List<Offset> points, double widthRatio) {
    if (points.length <= 2) return points;
    final epsilon = (widthRatio * 0.22).clamp(0.0008, 0.01);
    return _rdp(points, epsilon);
  }

  List<Offset> _rdp(List<Offset> points, double epsilon) {
    if (points.length <= 2) return points;

    var index = -1;
    var dmax2 = 0.0;
    final end = points.length - 1;
    for (var i = 1; i < end; i++) {
      final d2 = distanceSquaredToSegment(points[i], points[0], points[end]);
      if (d2.isFinite && d2 > dmax2) {
        index = i;
        dmax2 = d2;
      }
    }

    if (dmax2 <= epsilon * epsilon || index <= 0) {
      return [points.first, points.last];
    }

    final left = _rdp(points.sublist(0, index + 1), epsilon);
    final right = _rdp(points.sublist(index), epsilon);
    return [...left.sublist(0, left.length - 1), ...right];
  }

  double _roundTo(double value, int precision) {
    if (!value.isFinite) return 0.0;
    final f = math.pow(10, precision).toDouble();
    final scaled = value * f;
    if (!scaled.isFinite || scaled.abs() > 1e15) return value;
    return scaled.round() / f;
  }

  String _resolveMapKey(GameMap map) {
    final iconKey = extractMapIconKey(map.iconPath);
    if (iconKey != null) return iconKey;
    final fallback =
        map.name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
    return fallback.isNotEmpty ? fallback : 'map_${map.id}';
  }

  String _toHexColor(int value) {
    return '0x${value.toRadixString(16).toUpperCase().padLeft(8, '0')}';
  }

  String _escapeDartString(String value) {
    return value.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
  }
}

const int _quantizeScale = 1000;

class _LayerAreaBundle {
  final String floorKey;
  final String compactStrokes;

  const _LayerAreaBundle({
    required this.floorKey,
    required this.compactStrokes,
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
