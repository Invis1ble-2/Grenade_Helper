import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/area_service.dart';
import '../services/default_area_export_service.dart';
import '../services/tag_service.dart';
import 'area_auto_tag_preview_screen.dart';
import 'area_draw_screen.dart';

/// 默认区域标签开发者编辑器（仅 Debug 入口可见）。
class DefaultAreaTagDevEditorScreen extends ConsumerStatefulWidget {
  final GameMap gameMap;

  const DefaultAreaTagDevEditorScreen({super.key, required this.gameMap});

  @override
  ConsumerState<DefaultAreaTagDevEditorScreen> createState() =>
      _DefaultAreaTagDevEditorScreenState();
}

class _DefaultAreaTagDevEditorScreenState
    extends ConsumerState<DefaultAreaTagDevEditorScreen> {
  bool _loading = true;
  bool _isLoadingData = false;
  bool _isHandlingAction = false;
  int _loadGeneration = 0;
  List<Tag> _defaultAreaTags = [];
  List<MapLayer> _layers = [];
  Map<int, List<MapArea>> _areasByTagId = {};

  bool get _isActionBlocked =>
      _loading || _isLoadingData || _isHandlingAction;

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  static bool _isAreaNewer(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return true;
    if (a.updatedAt.isBefore(b.updatedAt)) return false;
    if (a.createdAt.isAfter(b.createdAt)) return true;
    if (a.createdAt.isBefore(b.createdAt)) return false;
    return a.id > b.id;
  }

  Future<List<MapArea>> _dedupeAndCleanupDefaultAreas({
    required List<MapArea> areas,
    required Set<int> defaultTagIds,
  }) async {
    final deduped = <String, MapArea>{};
    final obsolete = <MapArea>[];

    for (final area in areas) {
      final layerId = area.layerId;
      if (!defaultTagIds.contains(area.tagId)) continue;

      final key = '${area.tagId}:${layerId ?? 'global'}';
      final previous = deduped[key];
      if (previous == null) {
        deduped[key] = area;
        continue;
      }

      if (_isAreaNewer(area, previous)) {
        deduped[key] = area;
        obsolete.add(previous);
      } else {
        obsolete.add(area);
      }
    }

    if (obsolete.isNotEmpty) {
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return deduped.values.toList();
      final areaService = AreaService(isar);
      for (final area in obsolete) {
        if (!isar.isOpen) break;
        await areaService.deleteArea(area, deleteTag: false);
      }
    }

    return deduped.values.toList();
  }

  Future<void> _loadData() async {
    if (!mounted || _isLoadingData) return;
    _isLoadingData = true;
    final generation = ++_loadGeneration;
    try {
      if (!_loading) {
        setState(() => _loading = true);
      }
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      final tagService = TagService(isar);
      final areaService = AreaService(isar);

      await tagService.initializeSystemTags(
        widget.gameMap.id,
        widget.gameMap.name,
      );
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;

      final tags = await isar.tags
          .filter()
          .mapIdEqualTo(widget.gameMap.id)
          .dimensionEqualTo(TagDimension.area)
          .isSystemEqualTo(true)
          .sortBySortOrder()
          .findAll();
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;

      final allAreas = await areaService.getAreas(widget.gameMap.id);
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      final areas = await _dedupeAndCleanupDefaultAreas(
        areas: allAreas,
        defaultTagIds: tags.map((t) => t.id).toSet(),
      );
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;

      await widget.gameMap.layers.load();
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      final layers = widget.gameMap.layers.toList()
        ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

      final areasByTagId = <int, List<MapArea>>{};
      for (final area in areas) {
        areasByTagId.putIfAbsent(area.tagId, () => []).add(area);
      }

      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _defaultAreaTags = tags;
        _layers = layers;
        _areasByTagId = areasByTagId;
      });
    } catch (e) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && generation == _loadGeneration) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('加载默认区域失败：$e'), backgroundColor: Colors.red),
          );
        }
      });
    } finally {
      _isLoadingData = false;
      if (generation == _loadGeneration) {
        if (mounted) {
          setState(() => _loading = false);
        } else {
          _loading = false;
        }
      }
    }
  }

  Future<void> _runLockedAction(Future<void> Function() action) async {
    if (!mounted || _isActionBlocked || !_isCurrentRoute) return;
    setState(() => _isHandlingAction = true);
    try {
      await action();
    } finally {
      if (mounted) {
        setState(() => _isHandlingAction = false);
      } else {
        _isHandlingAction = false;
      }
    }
  }

  List<MapArea> _getAreasForTag(int tagId) {
    final list = _areasByTagId[tagId];
    if (list == null || list.isEmpty) return const [];
    final layerOrder = {for (final l in _layers) l.id: l.sortOrder};
    final sorted = List<MapArea>.from(list);
    sorted.sort((a, b) {
      final aLayer = a.layerId == null
          ? 1 << 29
          : (layerOrder[a.layerId] ?? 1 << 30);
      final bLayer = b.layerId == null
          ? 1 << 29
          : (layerOrder[b.layerId] ?? 1 << 30);
      if (aLayer != bLayer) return aLayer.compareTo(bLayer);
      if (a.createdAt.isAfter(b.createdAt)) return -1;
      if (a.createdAt.isBefore(b.createdAt)) return 1;
      return b.id.compareTo(a.id);
    });
    return sorted;
  }

  MapLayer? _findLayerById(int? layerId) {
    if (layerId == null) return null;
    for (final l in _layers) {
      if (l.id == layerId) return l;
    }
    return null;
  }

  String _layerNameById(int? layerId) =>
      layerId == null ? '全楼层' : (_findLayerById(layerId)?.name ?? '未知楼层');

  MapArea? _findPrimaryAreaForTag(int tagId) {
    final areas = _getAreasForTag(tagId);
    return areas.isEmpty ? null : areas.first;
  }

  Future<MapArea?> _pickAreaForTagAction(Tag tag, String title) async {
    final areas = _getAreasForTag(tag.id);
    if (areas.isEmpty) return null;
    if (areas.length == 1) return areas.first;
    if (!mounted || !_isCurrentRoute) return null;

    var isDialogClosing = false;
    void closeDialog(BuildContext ctx, [MapArea? area]) {
      if (!ctx.mounted ||
          isDialogClosing ||
          !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
        return;
      }
      isDialogClosing = true;
      Navigator.pop(ctx, area);
    }

    return showDialog<MapArea>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < areas.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                ListTile(
                  title: Text(_layerNameById(areas[i].layerId)),
                  subtitle: Text(
                    '创建于 ${areas[i].createdAt.toString().substring(0, 16)}',
                  ),
                  onTap: () => closeDialog(ctx, areas[i]),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => closeDialog(ctx),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }

  Future<void> _openDrawForTag(Tag tag) => _runLockedAction(() async {
        final isar = ref.read(isarProvider);
        if (!isar.isOpen) return;
        if (_layers.isEmpty) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('当前地图没有楼层数据，无法编辑'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }
        final existingArea = _findPrimaryAreaForTag(tag.id);
        final layer = _findLayerById(existingArea?.layerId) ?? _layers.first;

        if (!mounted || !_isCurrentRoute) return;
        final result = await Navigator.push<bool>(
          context,
          MaterialPageRoute(
            builder: (_) => AreaDrawScreen(
              gameMap: widget.gameMap,
              layer: layer,
              area: existingArea,
              existingTagId: tag.id,
              initialName: existingArea == null ? tag.name : null,
              initialColor: existingArea == null ? tag.colorValue : null,
              lockName: true,
            ),
          ),
        );
        if (result == true && mounted && isar.isOpen) await _loadData();
      });

  Future<void> _deleteAreaForTag(Tag tag) => _runLockedAction(() async {
        final isar = ref.read(isarProvider);
        if (!isar.isOpen) return;
        final target = await _pickAreaForTagAction(tag, '选择要删除的楼层区域');
        if (target == null || !mounted || !isar.isOpen || !_isCurrentRoute) {
          return;
        }

        var isDialogClosing = false;
        void closeDeleteDialog(BuildContext ctx, bool confirmed) {
          if (!ctx.mounted ||
              isDialogClosing ||
              !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
            return;
          }
          isDialogClosing = true;
          Navigator.pop(ctx, confirmed);
        }

        final confirm = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('删除区域数据'),
            content: Text(
              '确认删除「${tag.name}」在「${_layerNameById(target.layerId)}」的区域几何数据？',
            ),
            actions: [
              TextButton(
                onPressed: () => closeDeleteDialog(ctx, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => closeDeleteDialog(ctx, true),
                style: TextButton.styleFrom(foregroundColor: Colors.red),
                child: const Text('删除'),
              ),
            ],
          ),
        );
        if (confirm != true || !mounted || !isar.isOpen || !_isCurrentRoute) {
          return;
        }

        try {
          await AreaService(isar).deleteArea(target, deleteTag: false);
          if (!mounted || !isar.isOpen) return;
          sendOverlayCommand('reload_data');
          await _loadData();
        } catch (e) {
          if (e is IsarError && !isar.isOpen) return;
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('删除区域失败：$e'),
                backgroundColor: Colors.red,
              ),
            );
          }
          if (mounted && isar.isOpen) {
            sendOverlayCommand('reload_data');
            await _loadData();
          }
        }
      });

  Future<void> _previewAreaForTag(Tag tag) => _runLockedAction(() async {
        final isar = ref.read(isarProvider);
        if (!isar.isOpen) return;
        final target = await _pickAreaForTagAction(
          tag,
          '选择要预览标注的楼层区域',
        );
        if (!mounted || target == null || !isar.isOpen || !_isCurrentRoute) {
          return;
        }
        await _openAreaAutoTag(target);
      });

  Future<void> _openAreaAutoTag(MapArea area) async {
    final isar = ref.read(isarProvider);
    if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => AreaAutoTagPreviewScreen(
          gameMap: widget.gameMap,
          area: area,
        ),
      ),
    );
    if (mounted && isar.isOpen) await _loadData();
  }

  Future<void> _exportCurrentMap() => _runLockedAction(() async {
        final isar = ref.read(isarProvider);
        if (!isar.isOpen) return;
        const exportService = DefaultAreaExportService();
        final code = await exportService.exportCurrentMapDefaultAreaPresets(
          map: widget.gameMap,
          isar: isar,
        );

        if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
        await _showExportCodeDialog(code);
      });

  Future<void> _showExportCodeDialog(String code) async {
    if (!mounted || !_isCurrentRoute) return;
    var isDialogClosing = false;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('导出当前地图默认区域常量'),
        content: SizedBox(
          width: 760,
          child: SelectableText(
            code,
            style: const TextStyle(
              fontFamily: 'Consolas',
              fontSize: 12,
              height: 1.45,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (!ctx.mounted ||
                  isDialogClosing ||
                  !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
                return;
              }
              isDialogClosing = true;
              Navigator.pop(ctx);
            },
            child: const Text('关闭'),
          ),
          FilledButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: code));
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('已复制导出代码到剪贴板'),
                duration: Duration(seconds: 1),
              ));
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制代码'),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusScaffold(Widget body) {
    return Scaffold(
      appBar: AppBar(title: const Text('默认区域开发编辑器')),
      body: Center(child: body),
    );
  }

  Widget _buildTagAreaCard(Tag tag) {
    final areas = _getAreasForTag(tag.id);
    final done = areas.isNotEmpty;
    final color = Color(tag.colorValue);
    final layerNames = areas.map((e) => _layerNameById(e.layerId)).join('、');

    return Card(
      child: ListTile(
        leading: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.2),
            shape: BoxShape.circle,
            border: Border.all(color: color),
          ),
        ),
        title: Text(tag.name),
        subtitle: Text(
          done ? '已配置楼层：$layerNames' : '未配置区域数据',
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (done)
              IconButton(
                tooltip: '可视化自动添加该区域标签',
                onPressed:
                    _isActionBlocked ? null : () => _previewAreaForTag(tag),
                icon: const Icon(Icons.auto_awesome, color: Colors.greenAccent),
              ),
            IconButton(
              tooltip: done ? '编辑区域数据' : '新建区域数据',
              onPressed: _isActionBlocked ? null : () => _openDrawForTag(tag),
              icon: Icon(
                done ? Icons.edit : Icons.add,
                color: done ? Colors.blueAccent : Colors.lightGreenAccent,
              ),
            ),
            if (done)
              IconButton(
                tooltip: '删除区域几何',
                onPressed:
                    _isActionBlocked ? null : () => _deleteAreaForTag(tag),
                icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return _buildStatusScaffold(const CircularProgressIndicator());
    }
    if (_layers.isEmpty) {
      return _buildStatusScaffold(const Text('当前地图没有楼层数据，无法编辑'));
    }

    final completedCount = _defaultAreaTags
        .where((tag) => _getAreasForTag(tag.id).isNotEmpty)
        .length;

    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.gameMap.name} 默认区域开发编辑器'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _isActionBlocked ? null : _loadData,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: '导出当前地图默认区域常量',
            onPressed: _isActionBlocked ? null : _exportCurrentMap,
            icon: const Icon(Icons.code),
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            alignment: Alignment.centerLeft,
            child: Text('已配置 $completedCount / ${_defaultAreaTags.length}'),
          ),
          Expanded(
            child: _defaultAreaTags.isEmpty
                ? const Center(child: Text('当前地图没有系统区域标签'))
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _defaultAreaTags.length,
                    itemBuilder: (_, index) =>
                        _buildTagAreaCard(_defaultAreaTags[index]),
                  ),
          ),
        ],
      ),
    );
  }
}
