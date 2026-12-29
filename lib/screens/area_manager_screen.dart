import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/area_service.dart';
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
import '../widgets/responsive_scale_box.dart';
import 'area_auto_tag_preview_screen.dart';
import 'area_draw_screen.dart';
import 'default_area_tag_dev_editor_screen.dart';

/// 地图区域管理界面。
class AreaManagerScreen extends ConsumerStatefulWidget {
  final GameMap gameMap;

  const AreaManagerScreen({super.key, required this.gameMap});

  @override
  ConsumerState<AreaManagerScreen> createState() => _AreaManagerScreenState();
}

class _AreaManagerScreenState extends ConsumerState<AreaManagerScreen> {
  List<MapArea> _customAreas = [];
  List<MapArea> _defaultAreas = [];
  Map<int, Tag> _areaTagsById = {};
  Map<int, String> _layerNamesById = {};
  bool _isLoading = true;
  bool _isAutoTaggingAll = false;
  bool _isHandlingAreaAction = false;
  bool _autoTagByImpact = false;
  int _loadGeneration = 0;

  bool get _isActionBlocked =>
      _isLoading || _isAutoTaggingAll || _isHandlingAreaAction;

  bool get _isCurrentRoute => mounted && context.isCurrentRoute;

  @override
  void initState() {
    super.initState();
    _loadAreas();
  }

  void _showMessage(String text, {Color? backgroundColor}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), backgroundColor: backgroundColor),
    );
  }

  Future<void> _loadAreas() async {
    if (!mounted) return;
    final isar = ref.read(isarProvider);
    final generation = ++_loadGeneration;
    if (!_isLoading) {
      setState(() => _isLoading = true);
    }
    try {
      if (!isar.isOpen) return;
      final areas = await AreaService(isar).getAreas(widget.gameMap.id);
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      final areaTags = await isar.tags
          .filter()
          .mapIdEqualTo(widget.gameMap.id)
          .dimensionEqualTo(TagDimension.area)
          .findAll();
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;

      final tagsById = {for (final t in areaTags) t.id: t};
      await widget.gameMap.layers.load();
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      final layerNamesById = <int, String>{
        for (final layer in widget.gameMap.layers) layer.id: layer.name,
      };
      for (final area in areas) {
        final layerId = area.layerId;
        if (layerId == null || layerNamesById.containsKey(layerId)) continue;
        final layer = await isar.mapLayers.get(layerId);
        if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
        if (layer != null) {
          layerNamesById[layerId] = layer.name;
        }
      }
      final customAreas = <MapArea>[];
      final defaultAreas = <MapArea>[];
      for (final area in areas) {
        if (tagsById[area.tagId]?.isSystem == true) {
          defaultAreas.add(area);
        } else {
          customAreas.add(area);
        }
      }

      customAreas.sort(compareMapAreasByRecency);
      defaultAreas.sort(compareMapAreasByRecency);

      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _customAreas = customAreas;
        _defaultAreas = defaultAreas;
        _areaTagsById = tagsById;
        _layerNamesById = layerNamesById;
      });
    } catch (e) {
      if (isClosedIsarError(e, isar)) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && generation == _loadGeneration) {
          _showMessage('加载区域失败：$e', backgroundColor: Colors.red);
        }
      });
    } finally {
      if (generation == _loadGeneration) {
        if (mounted) {
          setState(() => _isLoading = false);
        } else {
          _isLoading = false;
        }
      }
    }
  }

  Future<void> _runAreaAction(
    Future<void> Function(Isar isar) action, {
    bool requireOpenIsar = true,
  }) async {
    final isar = ref.read(isarProvider);
    if (!mounted ||
        _isActionBlocked ||
        (requireOpenIsar && !isar.isOpen) ||
        !_isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingAreaAction = true);
    try {
      await action(isar);
    } on IsarError catch (e) {
      if (!isClosedIsarError(e, isar)) rethrow;
    } finally {
      if (mounted) {
        setState(() => _isHandlingAreaAction = false);
      } else {
        _isHandlingAreaAction = false;
      }
    }
  }

  Future<void> _createArea() => _runAreaAction((isar) async {
        await widget.gameMap.layers.load();
        if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
        final layers = widget.gameMap.layers.toList();
        final layer = await pickOrDefaultMapLayer(context, layers);
        if (layer == null || !mounted || !isar.isOpen || !_isCurrentRoute) {
          return;
        }

        final result = await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) =>
                AreaDrawScreen(gameMap: widget.gameMap, layer: layer),
          ),
        );
        if (result == true && mounted && isar.isOpen) await _loadAreas();
      });

  Future<void> _deleteArea(MapArea area) => _runAreaAction((isar) async {
        try {
          final isDefault = _areaTagsById[area.tagId]?.isSystem == true;
          final sameTagAreas =
              await isar.mapAreas.filter().tagIdEqualTo(area.tagId).findAll();
          if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
          final hasOtherAreas =
              sameTagAreas.any((other) => other.id != area.id);

          final String contentText;
          if (isDefault) {
            contentText = '确定删除区域 "${area.name}"？\n仅删除区域几何，保留默认标签。';
          } else if (hasOtherAreas) {
            contentText = '确定删除区域 "${area.name}"？\n其他楼层仍有同标签区域，将保留标签并仅清理本层绑定。';
          } else {
            contentText = '确定删除区域 "${area.name}"？\n关联的标签也会被删除。';
          }

          final closeGuard = DialogCloseGuard();
          final confirm = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              scrollable: true,
              title: const Text('删除区域'),
              content: Text(contentText),
              actions: [
                TextButton(
                  onPressed: () => closeGuard.pop(ctx, false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: () => closeGuard.pop(ctx, true),
                  style: TextButton.styleFrom(foregroundColor: Colors.red),
                  child: const Text('删除'),
                ),
              ],
            ),
          );
          if (confirm != true || !mounted || !isar.isOpen) return;

          await AreaService(isar).deleteArea(area, deleteTag: !isDefault);
          if (!mounted || !isar.isOpen) return;
          sendOverlayCommand('reload_data');
          await _loadAreas();
        } catch (e) {
          if (isClosedIsarError(e, isar)) return;
          if (mounted) {
            _showMessage('删除区域失败：$e', backgroundColor: Colors.red);
          }
          if (mounted && isar.isOpen) {
            sendOverlayCommand('reload_data');
            await _loadAreas();
          }
        }
      });

  Future<void> _editArea(MapArea area) => _runAreaAction((isar) async {
        final MapLayer? layer;
        if (area.layerId == null) {
          await widget.gameMap.layers.load();
          if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
          final layers = widget.gameMap.layers.toList()
            ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
          if (layers.isEmpty) {
            _showMessage('当前地图没有楼层，无法编辑', backgroundColor: Colors.red);
            return;
          }
          layer = await pickOrDefaultMapLayer(context, layers);
          if (layer == null || !mounted || !isar.isOpen || !_isCurrentRoute) {
            return;
          }
        } else {
          layer = await isar.mapLayers.get(area.layerId!);
          if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
          if (layer == null) {
            _showMessage('关联楼层不存在', backgroundColor: Colors.red);
            return;
          }
        }

        final result = await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => AreaDrawScreen(
              gameMap: widget.gameMap,
              layer: layer!,
              area: area,
              existingTagId: area.tagId,
            ),
          ),
        );
        if (result == true && mounted && isar.isOpen) await _loadAreas();
      });

  Future<void> _openAreaAutoTag(MapArea area) => _runAreaAction((isar) async {
        await widget.gameMap.layers.load();
        if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
        if (widget.gameMap.layers.isEmpty) {
          _showMessage('当前地图没有楼层，无法可视化标注', backgroundColor: Colors.red);
          return;
        }
        await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => AreaAutoTagPreviewScreen(
              gameMap: widget.gameMap,
              area: area,
            ),
          ),
        );
        if (mounted && isar.isOpen) await _loadAreas();
      });

  Future<bool?> _confirmAutoTagMode() async {
    if (!mounted || !context.isCurrentRoute) return null;
    bool selectedByImpact = _autoTagByImpact;
    final closeGuard = DialogCloseGuard();

    return showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          scrollable: true,
          title: const Text('全图自动添加区域标签'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('将按当前区域数据为该地图所有道具自动同步区域标签。'),
              const SizedBox(height: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment<bool>(value: false, label: Text('按站位')),
                  ButtonSegment<bool>(value: true, label: Text('按爆点')),
                ],
                selected: {selectedByImpact},
                onSelectionChanged: (values) {
                  setDialogState(() => selectedByImpact = values.first);
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => closeGuard.pop<bool>(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => closeGuard.pop<bool>(ctx, selectedByImpact),
              child: const Text('开始'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _quickAutoTagAllGrenades() async {
    final isar = ref.read(isarProvider);
    if (!mounted || _isActionBlocked || !isar.isOpen || !_isCurrentRoute) {
      return;
    }
    if (_customAreas.isEmpty && _defaultAreas.isEmpty) {
      _showMessage('当前地图还没有区域数据，无法自动添加标签', backgroundColor: Colors.orange);
      return;
    }

    setState(() => _isHandlingAreaAction = true);
    bool? useImpactPoint;
    try {
      useImpactPoint = await _confirmAutoTagMode();
      if (useImpactPoint == null || !mounted || !isar.isOpen) return;
      setState(() {
        _autoTagByImpact = useImpactPoint!;
        _isAutoTaggingAll = true;
      });
    } finally {
      if (mounted) {
        setState(() => _isHandlingAreaAction = false);
      } else {
        _isHandlingAreaAction = false;
      }
    }

    try {
      final result = await AreaService(isar).autoTagAllGrenades(
        widget.gameMap.id,
        useImpactPoint: useImpactPoint,
      );
      if (!mounted || !isar.isOpen) return;
      sendOverlayCommand('reload_data');
      _showMessage(
        '${useImpactPoint ? "按爆点" : "按站位"}全图同步完成：处理${result.processedGrenades}个，命中${result.matchedGrenades}个，新增${result.addedLinks}条，移除${result.removedLinks}条',
        backgroundColor: Colors.green,
      );
    } catch (e) {
      if (isClosedIsarError(e, isar)) return;
      _showMessage('全图自动添加失败：$e', backgroundColor: Colors.red);
    } finally {
      if (mounted) {
        setState(() => _isAutoTaggingAll = false);
      } else {
        _isAutoTaggingAll = false;
      }
    }
  }

  Future<void> _openDevEditor() => _runAreaAction(
        requireOpenIsar: false,
        (_) async {
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) =>
                  DefaultAreaTagDevEditorScreen(gameMap: widget.gameMap),
            ),
          );
          if (mounted) await _loadAreas();
        },
      );

  @override
  Widget build(BuildContext context) {
    final appBarActions = <Widget>[
      IconButton(
        tooltip: '全图自动添加区域标签',
        onPressed: _isActionBlocked ? null : _quickAutoTagAllGrenades,
        icon: _isAutoTaggingAll
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.auto_fix_high),
      ),
      if (kDebugMode)
        IconButton(
          tooltip: '默认标签开发编辑器',
          icon: const Icon(Icons.construction_outlined),
          onPressed: _isActionBlocked ? null : _openDevEditor,
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.gameMap.name} 区域管理'),
        actions: appBarActions,
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _isActionBlocked ? null : _createArea,
        icon: const Icon(Icons.add),
        label: const Text('新建区域'),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : (_customAreas.isEmpty && _defaultAreas.isEmpty)
              ? _buildEmptyState()
              : ListView(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    16,
                    16,
                    context.scaledSize(96, 16),
                  ),
                  children: [
                    if (_customAreas.isNotEmpty) ...[
                      _buildSectionHeader('自定义区域', _customAreas.length),
                      ..._customAreas.map(_buildAreaTile),
                    ],
                    if (_defaultAreas.isNotEmpty) ...[
                      _buildSectionHeader('默认标签区域', _defaultAreas.length),
                      ..._defaultAreas.map(_buildAreaTile),
                    ],
                  ],
                ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.map_outlined, size: 64, color: Colors.grey[600]),
          const SizedBox(height: 16),
          Text(
            '暂无区域',
            style: TextStyle(color: Colors.grey[500], fontSize: 16),
          ),
          const SizedBox(height: 8),
          const Text(
            '点击下方按钮创建区域',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(String title, int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
      child: Row(
        children: [
          Flexible(
            child: Text(
              title,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '$count',
            style: TextStyle(color: Colors.grey[400], fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _compactAreaActionButton({
    required IconData icon,
    required Color color,
    required VoidCallback onPressed,
    String? tooltip,
  }) {
    return IconButton(
      tooltip: tooltip,
      onPressed: _isActionBlocked ? null : onPressed,
      icon: Icon(icon, color: color),
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(32, 32),
      ),
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
    );
  }

  Widget _buildAreaTile(MapArea area) {
    final isDefault = _areaTagsById[area.tagId]?.isSystem == true;
    final areaColor = Color(area.colorValue);
    final layerLabel = area.layerId == null
        ? '全楼层'
        : (_layerNamesById[area.layerId!] ?? '未知楼层');
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        leading: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: areaColor.withValues(alpha: 0.3),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: areaColor),
          ),
          child: Icon(Icons.map, color: areaColor),
        ),
        title: Text(area.name, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          isDefault
              ? '默认标签 · $layerLabel'
              : '自定义 · $layerLabel · 创建于 ${area.createdAt.toString().substring(0, 16)}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _compactAreaActionButton(
              tooltip: '可视化自动添加该区域标签',
              icon: Icons.auto_awesome,
              color: Colors.greenAccent,
              onPressed: () => _openAreaAutoTag(area),
            ),
            _compactAreaActionButton(
              icon: Icons.edit_outlined,
              color: Colors.blueAccent,
              onPressed: () => _editArea(area),
            ),
            _compactAreaActionButton(
              icon: Icons.delete_outline,
              color: Colors.redAccent,
              onPressed: () => _deleteArea(area),
            ),
          ],
        ),
      ),
    );
  }
}
