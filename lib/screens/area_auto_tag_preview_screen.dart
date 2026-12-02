import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';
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
  static const double _minZoomScaleMultiplier = 0.8;
  static const double _maxZoomScaleMultiplier = 4.0;

  late final PhotoViewController _photoViewController;
  late final AreaService _areaService;
  bool _photoViewDetached = false;

  bool _isLoading = true;
  bool _isSyncing = false;
  bool _isShowingMatchedSheet = false;
  int _loadGeneration = 0;
  String? _loadErrorMessage;
  bool _showImpact = false;
  bool _tagByImpact = false;
  bool _showOnlyMatched = false;

  MapArea? _liveArea;
  MapLayer? _layer;
  List<MapLayer> _availableLayers = [];
  int? _selectedPreviewLayerId;
  Map<int, int> _grenadeLayerIdById = {};
  List<Grenade> _grenades = [];
  Set<int> _inAreaThrowIds = {};
  Set<int> _inAreaImpactIds = {};
  Set<int> _existingTagGrenadeIds = {};
  List<List<AreaStrokeData>> _strokeGroups = [];

  MapArea get _activeArea => _liveArea ?? widget.area;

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
    final isar = ref.read(isarProvider);
    if (!mounted || !isar.isOpen) {
      if (mounted && _isLoading) {
        setState(() => _isLoading = false);
      }
      return false;
    }
    final generation = ++_loadGeneration;
    if (showLoading) {
      setState(() => _isLoading = true);
    }
    try {
      final evaluation = await _areaService.evaluateAreaScope(
        _activeArea,
        previewLayerId: _selectedPreviewLayerId,
      );
      if (!mounted || generation != _loadGeneration || !isar.isOpen) {
        return false;
      }
      setState(() {
        _loadErrorMessage = null;
        _liveArea = evaluation.liveArea ?? _liveArea;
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
      if (e is IsarError && !isar.isOpen) return false;
      if (mounted && generation == _loadGeneration) {
        setState(() {
          _selectedPreviewLayerId = _layer?.id;
          _loadErrorMessage = e is StateError ? e.message : '$e';
        });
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
    final isar = ref.read(isarProvider);
    if (_isSyncing || !mounted || !isar.isOpen) return;
    final useImpactPoint = _tagByImpact;
    setState(() => _isSyncing = true);

    try {
      final result = await _areaService.syncAreaTag(
        _activeArea,
        useImpactPoint: useImpactPoint,
      );
      if (!mounted || !isar.isOpen) return;
      sendOverlayCommand('reload_data');

      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '${useImpactPoint ? "按爆点" : "按站位"}同步：处理${result.processedGrenades}个，命中${result.matchedGrenades}个，新增${result.addedLinks}条，移除${result.removedLinks}条'),
        backgroundColor: Colors.green,
      ));
      await _loadData(showLoading: false);
    } catch (e) {
      if (e is IsarError && !isar.isOpen) return;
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

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  Future<void> _showGrenadeListForPoint(Grenade anchor) async {
    if (!mounted || _isShowingMatchedSheet || !_isCurrentRoute) return;
    final matchedSet = _showImpact ? _inAreaImpactIds : _inAreaThrowIds;
    if (!matchedSet.contains(anchor.id)) return;

    final group = _grenades.where((g) {
      if (_activeArea.layerId == null &&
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
    if (!mounted || !_isCurrentRoute) return;
    _isShowingMatchedSheet = true;
    try {
      await showAreaMatchedGrenadesSheet(context, items);
    } finally {
      _isShowingMatchedSheet = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('区域可视化标注 - ${_activeArea.name}'),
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
      return Center(
        child: Text(
          _loadErrorMessage != null
              ? '加载区域预览失败：$_loadErrorMessage'
              : '区域关联楼层不存在，无法预览',
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(1.0);
        final constrainPanels = constraints.hasBoundedHeight &&
            constraints.maxHeight.isFinite &&
            textScale > 1.2;
        final header = AreaPreviewHeader(
          displayMatched: _displayMatched,
          displayTotal: _displayTotal,
          showImpact: _showImpact,
          tagByImpact: _tagByImpact,
          showOnlyMatched: _showOnlyMatched,
          isSyncing: _isSyncing,
          onShowImpactChanged: (v) => setState(() => _showImpact = v),
          onTagByImpactChanged: (v) => setState(() => _tagByImpact = v),
          onShowOnlyMatchedChanged: (v) => setState(() => _showOnlyMatched = v),
        );
        final diffBanner = _buildSyncDiffBanner(context);
        final layerSwitcher =
            (_activeArea.layerId == null && _availableLayers.length > 1)
                ? _buildLayerSwitcherBar(context)
                : null;
        final bottomBar = AreaPreviewBottomBar(
          isLoading: _isLoading,
          isSyncing: _isSyncing,
          onRefresh: () => _loadData(showLoading: _layer == null),
          onSync: _syncAreaTag,
        );
        if (!constrainPanels) {
          return Column(
            children: [
              header,
              diffBanner,
              if (layerSwitcher != null) layerSwitcher,
              Expanded(child: _buildMapPreview()),
              bottomBar,
            ],
          );
        }
        return Column(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * 0.42,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    header,
                    diffBanner,
                    if (layerSwitcher != null) layerSwitcher,
                  ],
                ),
              ),
            ),
            Expanded(child: _buildMapPreview()),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * 0.22,
              ),
              child: SingleChildScrollView(child: bottomBar),
            ),
          ],
        );
      },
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

  void _handleMouseWheelZoom(
    PointerScrollEvent event,
    BoxConstraints constraints,
    Size childSize,
  ) {
    final viewportWidth = constraints.maxWidth;
    final viewportHeight = constraints.maxHeight;
    if (!constraints.hasBoundedWidth ||
        !constraints.hasBoundedHeight ||
        !viewportWidth.isFinite ||
        !viewportHeight.isFinite ||
        viewportWidth <= 0 ||
        viewportHeight <= 0 ||
        !childSize.width.isFinite ||
        !childSize.height.isFinite ||
        childSize.width <= 0 ||
        childSize.height <= 0) {
      return;
    }

    final scrollDelta = event.scrollDelta.dy;
    if (!scrollDelta.isFinite || scrollDelta == 0) return;

    final containedScale = math.min(
      viewportWidth / childSize.width,
      viewportHeight / childSize.height,
    );
    final coveredScale = math.max(
      viewportWidth / childSize.width,
      viewportHeight / childSize.height,
    );
    final minScale = containedScale * _minZoomScaleMultiplier;
    final maxScale = math.max(minScale, coveredScale * _maxZoomScaleMultiplier);

    final rawScale = _photoViewController.scale ?? containedScale;
    final currentPosition = _photoViewController.position;
    if (!rawScale.isFinite ||
        rawScale <= 0 ||
        !currentPosition.dx.isFinite ||
        !currentPosition.dy.isFinite ||
        !event.localPosition.dx.isFinite ||
        !event.localPosition.dy.isFinite) {
      return;
    }

    final zoomFactor = scrollDelta > 0 ? 0.9 : 1.1;
    final newScale = (rawScale * zoomFactor).clamp(minScale, maxScale);
    if (!newScale.isFinite || (newScale - rawScale).abs() < 0.0001) return;

    final viewportCenter = Offset(viewportWidth / 2, viewportHeight / 2);
    final cursorPosition = event.localPosition - viewportCenter;
    final scaleRatio = newScale / rawScale;
    final newPosition =
        cursorPosition * (1 - scaleRatio) + currentPosition * scaleRatio;
    if (!newPosition.dx.isFinite || !newPosition.dy.isFinite) return;

    _photoViewController.updateMultiple(
      scale: newScale,
      position: newPosition,
    );
  }

  Widget _buildMapPreview() {
    return ClipRect(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (!constraints.hasBoundedWidth ||
              !constraints.hasBoundedHeight ||
              !constraints.maxWidth.isFinite ||
              !constraints.maxHeight.isFinite ||
              constraints.maxWidth <= 0 ||
              constraints.maxHeight <= 0) {
            _photoViewDetached = true;
            return const ColoredBox(color: Colors.black);
          }
          final imageBounds = computeAreaPreviewImageBounds(
              constraints.maxWidth, constraints.maxHeight);
          if (!imageBounds.width.isFinite ||
              !imageBounds.height.isFinite ||
              imageBounds.width <= 0 ||
              imageBounds.height <= 0) {
            _photoViewDetached = true;
            return const ColoredBox(color: Colors.black);
          }
          if (_photoViewDetached) {
            _photoViewDetached = false;
            // 重挂前复位控制器并同步 prevValue，避免 PhotoView 首帧沿用旧缩放
            _photoViewController.reset();
            _photoViewController.prevValue = _photoViewController.value;
          }
          final childSize = Size(imageBounds.width, imageBounds.height);
          // child 已由 PhotoView 紧约束为 childSize 并居中，内部绘制与标点零偏移对齐
          final childBounds = (
            width: childSize.width,
            height: childSize.height,
            offsetX: 0.0,
            offsetY: 0.0,
          );
          return Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                _handleMouseWheelZoom(event, constraints, childSize);
              }
            },
            child: PhotoView.customChild(
              controller: _photoViewController,
              childSize: childSize,
              minScale:
                  PhotoViewComputedScale.contained * _minZoomScaleMultiplier,
              maxScale:
                  PhotoViewComputedScale.covered * _maxZoomScaleMultiplier,
              initialScale: PhotoViewComputedScale.contained,
              backgroundDecoration: const BoxDecoration(color: Colors.black),
              child: Stack(
                children: [
                  _buildLayerImage(childSize),
                  ..._strokeGroups.map(
                    (strokes) => Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: AreaScopePainter(
                            strokes: strokes,
                            color: Color(_activeArea.colorValue),
                            imageBounds: childBounds,
                          ),
                        ),
                      ),
                    ),
                  ),
                  ..._buildMarkers(childBounds),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildLayerImage(Size childSize) {
    final fallback = Container(
      width: childSize.width,
      height: childSize.height,
      color: Colors.black,
    );
    final provider = imageProviderFromPath(_layer!.assetPath);
    if (provider == null) return fallback;
    return Image(
      image: provider,
      width: childSize.width,
      height: childSize.height,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => fallback,
    );
  }

  List<Widget> _buildMarkers(AreaPreviewImageBounds imageBounds) {
    const markerSize = 14.0;
    final widgets = <Widget>[];

    for (final g in _grenades) {
      if (_activeArea.layerId == null &&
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
      if (!x.isFinite ||
          !y.isFinite ||
          !imageBounds.width.isFinite ||
          !imageBounds.height.isFinite ||
          !imageBounds.offsetX.isFinite ||
          !imageBounds.offsetY.isFinite ||
          imageBounds.width <= 0 ||
          imageBounds.height <= 0) {
        continue;
      }
      final safeX = x.clamp(-1.0, 2.0);
      final safeY = y.clamp(-1.0, 2.0);
      final left = imageBounds.offsetX + safeX * imageBounds.width - markerSize / 2;
      final top = imageBounds.offsetY + safeY * imageBounds.height - markerSize / 2;
      if (!left.isFinite || !top.isFinite) continue;
      final color = matched ? Colors.greenAccent : Colors.white54;
      widgets.add(Positioned(
        left: left,
        top: top,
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
