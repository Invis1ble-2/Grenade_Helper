import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_view/photo_view.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/map_area.dart';
import '../providers.dart';
import '../services/area/area_geometry.dart';
import '../services/area_service.dart';
import '../widgets/path_image_provider.dart';
import 'area_auto_tag/area_preview_widgets.dart';
import 'area_auto_tag/area_scope_painter.dart';

/// 区域可视化自动打标签预览页面。
class AreaAutoTagPreviewScreen extends ConsumerStatefulWidget {
  final GameMap gameMap;
  final MapArea area;

  const AreaAutoTagPreviewScreen({
    super.key,
    required this.gameMap,
    required this.area,
  });

  @override
  ConsumerState<AreaAutoTagPreviewScreen> createState() =>
      _AreaAutoTagPreviewScreenState();
}

class _AreaAutoTagPreviewScreenState
    extends ConsumerState<AreaAutoTagPreviewScreen> {
  late final PhotoViewController _photoViewController;
  late final AreaService _areaService;
  bool _photoViewDetached = false;

  bool _isLoading = true;
  bool _isSyncing = false;
  int _loadGeneration = 0;
  bool _showImpact = false;
  bool _tagByImpact = false;
  bool _showOnlyMatched = false;

  MapLayer? _layer;
  List<MapLayer> _availableLayers = [];
  int? _selectedPreviewLayerId;
  Map<int, int> _grenadeLayerIdById = {};
  List<Grenade> _grenades = [];
  Set<int> _inAreaThrowIds = {};
  Set<int> _inAreaImpactIds = {};
  Set<int> _existingTagGrenadeIds = {};
  List<List<AreaStrokeData>> _strokeGroups = [];

  @override
  void initState() {
    super.initState();
    _photoViewController = PhotoViewController();
    final isar = ref.read(isarProvider);
    _areaService = AreaService(isar);
    final initialStrokes = parseAreaStrokes(widget.area.strokes);
    _strokeGroups = initialStrokes.isEmpty ? [] : [initialStrokes];
    _loadData();
  }

  @override
  void dispose() {
    _photoViewController.dispose();
    super.dispose();
  }

  Future<bool> _loadData({bool showLoading = true}) async {
    final generation = ++_loadGeneration;
    if (showLoading) {
      setState(() => _isLoading = true);
    }
    try {
      final evaluation = await _areaService.evaluateAreaScope(
        widget.area,
        previewLayerId: _selectedPreviewLayerId,
      );
      if (!mounted || generation != _loadGeneration) return false;
      setState(() {
        _layer = evaluation.previewLayer;
        _availableLayers = evaluation.availableLayers;
        _selectedPreviewLayerId = evaluation.previewLayer?.id;
        _grenadeLayerIdById = evaluation.grenadeLayerIdById;
        _grenades = evaluation.grenades;
        _inAreaThrowIds = evaluation.inAreaThrowIds;
        _inAreaImpactIds = evaluation.inAreaImpactIds;
        _existingTagGrenadeIds = evaluation.existingTagGrenadeIds;
        _strokeGroups = evaluation.previewLayerStrokeGroups;
      });
      return true;
    } catch (e) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _selectedPreviewLayerId = _layer?.id);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('加载区域预览失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
      return false;
    } finally {
      if (mounted && generation == _loadGeneration && _isLoading) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _syncAreaTag() async {
    if (_isSyncing) return;
    final useImpactPoint = _tagByImpact;
    setState(() => _isSyncing = true);

    try {
      final result = await _areaService.syncAreaTag(
        widget.area,
        useImpactPoint: useImpactPoint,
      );
      sendOverlayCommand('reload_data');

      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '${useImpactPoint ? "按爆点" : "按站位"}同步：处理${result.processedGrenades}个，命中${result.matchedGrenades}个，新增${result.addedLinks}条，移除${result.removedLinks}条'),
        backgroundColor: Colors.green,
      ));
      await _loadData(showLoading: false);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('同步区域标签失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted && _isSyncing) {
        setState(() => _isSyncing = false);
      }
    }
  }

  ({int existing, int willAdd, int willRemove}) _buildSyncPreviewCounts() {
    final candidates =
        _tagByImpact ? _grenades.where(hasValidImpactPoint) : _grenades;
    final candidateIds = candidates.map((g) => g.id).toSet();
    final targetIds = _tagByImpact ? _inAreaImpactIds : _inAreaThrowIds;
    final existingInScope = _existingTagGrenadeIds.intersection(candidateIds);
    return (
      existing: existingInScope.length,
      willAdd: targetIds.difference(existingInScope).length,
      willRemove: existingInScope.difference(targetIds).length,
    );
  }

  int get _displayTotal {
    if (_showImpact) {
      return _grenades.where(hasValidImpactPoint).length;
    }
    return _grenades.length;
  }

  int get _displayMatched =>
      _showImpact ? _inAreaImpactIds.length : _inAreaThrowIds.length;

  Future<void> _showGrenadeListForPoint(Grenade anchor) async {
    final matchedSet = _showImpact ? _inAreaImpactIds : _inAreaThrowIds;
    if (!matchedSet.contains(anchor.id)) return;

    final group = _grenades.where((g) {
      if (widget.area.layerId == null &&
          _layer != null &&
          _grenadeLayerIdById[g.id] != _layer!.id) {
        return false;
      }
      if (!matchedSet.contains(g.id)) return false;
      if (_showImpact) {
        if (!hasValidImpactPoint(anchor) || !hasValidImpactPoint(g)) {
          return false;
        }
        return (g.impactXRatio! - anchor.impactXRatio!).abs() < 1e-6 &&
            (g.impactYRatio! - anchor.impactYRatio!).abs() < 1e-6;
      }
      return (g.xRatio - anchor.xRatio).abs() < 1e-6 &&
          (g.yRatio - anchor.yRatio).abs() < 1e-6;
    }).toList();

    final items = group.isEmpty ? [anchor] : group;
    if (!mounted) return;
    await showAreaMatchedGrenadesSheet(context, items);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('区域可视化标注 - ${widget.area.name}'),
        actions: [
          IconButton(
            onPressed: (_isLoading || _isSyncing)
                ? null
                : () => _loadData(showLoading: _layer == null),
            icon: const Icon(Icons.refresh),
            tooltip: '刷新数据',
          ),
        ],
      ),
      body: _buildPreviewBody(context),
    );
  }

  Widget _buildPreviewBody(BuildContext context) {
    if (_isLoading) {
      _photoViewDetached = true;
      return const Center(child: CircularProgressIndicator());
    }
    if (_layer == null) {
      _photoViewDetached = true;
      return const Center(child: Text('区域关联楼层不存在，无法预览'));
    }
    return Column(
      children: [
        AreaPreviewHeader(
          displayMatched: _displayMatched,
          displayTotal: _displayTotal,
          showImpact: _showImpact,
          tagByImpact: _tagByImpact,
          showOnlyMatched: _showOnlyMatched,
          isSyncing: _isSyncing,
          onShowImpactChanged: (v) => setState(() => _showImpact = v),
          onTagByImpactChanged: (v) => setState(() => _tagByImpact = v),
          onShowOnlyMatchedChanged: (v) => setState(() => _showOnlyMatched = v),
        ),
        _buildSyncDiffBanner(context),
        if (widget.area.layerId == null && _availableLayers.length > 1)
          _buildLayerSwitcherBar(context),
        Expanded(child: _buildMapPreview()),
        AreaPreviewBottomBar(
          isLoading: _isLoading,
          isSyncing: _isSyncing,
          onRefresh: () => _loadData(showLoading: _layer == null),
          onSync: _syncAreaTag,
        ),
      ],
    );
  }

  Widget _buildLayerSwitcherBar(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            Text(
              '预览楼层：',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            ..._availableLayers.map(
              (layer) => Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(layer.name),
                  selected: layer.id == _layer?.id,
                  onSelected: _isSyncing
                      ? null
                      : (selected) {
                          if (!selected ||
                              layer.id == _selectedPreviewLayerId) {
                            return;
                          }
                          setState(() => _selectedPreviewLayerId = layer.id);
                          _loadData(showLoading: false);
                        },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSyncDiffBanner(BuildContext context) {
    final counts = _buildSyncPreviewCounts();
    final modeLabel = _tagByImpact ? '按爆点' : '按站位';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Text(
        '$modeLabel同步预览：已有标签 ${counts.existing} · 预计新增 +${counts.willAdd} · 预计移除 -${counts.willRemove}',
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildMapPreview() {
    return ClipRect(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
            _photoViewDetached = true;
            return const ColoredBox(color: Colors.black);
          }
          if (_photoViewDetached) {
            _photoViewDetached = false;
            // 重挂前复位控制器并同步 prevValue，避免 PhotoView 首帧沿用旧缩放
            _photoViewController.reset();
            _photoViewController.prevValue = _photoViewController.value;
          }
          final imageBounds = computeAreaPreviewImageBounds(
              constraints.maxWidth, constraints.maxHeight);
          return PhotoView.customChild(
            controller: _photoViewController,
            minScale: PhotoViewComputedScale.contained * 0.8,
            maxScale: PhotoViewComputedScale.covered * 4.0,
            initialScale: PhotoViewComputedScale.contained,
            backgroundDecoration: const BoxDecoration(color: Colors.black),
            child: Stack(
              children: [
                _buildLayerImage(constraints),
                ..._strokeGroups.map(
                  (strokes) => Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: AreaScopePainter(
                          strokes: strokes,
                          color: Color(widget.area.colorValue),
                          imageBounds: imageBounds,
                        ),
                      ),
                    ),
                  ),
                ),
                ..._buildMarkers(imageBounds),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildLayerImage(BoxConstraints constraints) {
    final fallback = Container(
      width: constraints.maxWidth,
      height: constraints.maxHeight,
      color: Colors.black,
    );
    final provider = imageProviderFromPath(_layer!.assetPath);
    if (provider == null) return fallback;
    return Image(
      image: provider,
      width: constraints.maxWidth,
      height: constraints.maxHeight,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => fallback,
    );
  }

  List<Widget> _buildMarkers(AreaPreviewImageBounds imageBounds) {
    const markerSize = 14.0;
    final widgets = <Widget>[];

    for (final g in _grenades) {
      if (widget.area.layerId == null &&
          _layer != null &&
          _grenadeLayerIdById[g.id] != _layer!.id) {
        continue;
      }
      double? x;
      double? y;
      bool matched;
      IconData icon;

      if (_showImpact) {
        if (!hasValidImpactPoint(g)) continue;
        x = g.impactXRatio!;
        y = g.impactYRatio!;
        matched = _inAreaImpactIds.contains(g.id);
        icon = Icons.adjust;
      } else {
        x = g.xRatio;
        y = g.yRatio;
        matched = _inAreaThrowIds.contains(g.id);
        icon = Icons.place;
      }

      if (_showOnlyMatched && !matched) continue;
      final color = matched ? Colors.greenAccent : Colors.white54;
      widgets.add(Positioned(
        left: imageBounds.offsetX + x * imageBounds.width - markerSize / 2,
        top: imageBounds.offsetY + y * imageBounds.height - markerSize / 2,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: matched ? () => _showGrenadeListForPoint(g) : null,
          child: Container(
            width: markerSize,
            height: markerSize,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.18),
              shape: BoxShape.circle,
              border: Border.all(color: color, width: 1.4),
            ),
            child: Icon(icon, size: 10, color: color),
          ),
        ),
      ));
    }
    return widgets;
  }
}
