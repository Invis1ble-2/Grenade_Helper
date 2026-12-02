import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../main.dart' show sendOverlayCommand;
import '../models.dart';
import '../models/map_area.dart';
import '../models/tag.dart';
import '../providers.dart';
import '../services/area_service.dart';
import '../services/tag_service.dart';
import 'area_draw_screen.dart';
import 'tag_manager/tag_group_list.dart';
import 'tag_manager/tag_manager_dialogs.dart';

/// 地图标签管理页面。
class TagManagerScreen extends ConsumerStatefulWidget {
  final int mapId;
  final String mapName;

  const TagManagerScreen({
    super.key,
    required this.mapId,
    required this.mapName,
  });

  @override
  ConsumerState<TagManagerScreen> createState() => _TagManagerScreenState();
}

class _TagManagerScreenState extends ConsumerState<TagManagerScreen> {
  late TagService _tagService;
  List<Tag> _tags = [];
  bool _isLoading = true;
  bool _isHandlingTagDialog = false;
  int _loadGeneration = 0;

  bool get _isCurrentRoute => ModalRoute.of(context)?.isCurrent ?? true;

  @override
  void initState() {
    super.initState();
    _tagService = TagService(ref.read(isarProvider));
    _initService();
  }

  Future<void> _initService() async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    if (!_isLoading) {
      setState(() => _isLoading = true);
    }
    var delegatedToLoadTags = false;
    try {
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      await _tagService.initializeSystemTags(widget.mapId, widget.mapName);
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      delegatedToLoadTags = true;
      await _loadTags();
    } catch (e) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && generation == _loadGeneration) {
          _showErrorSnackBar('初始化标签失败：${_formatErrorMessage(e)}');
        }
      });
    } finally {
      if (!delegatedToLoadTags && generation == _loadGeneration) {
        if (mounted) {
          setState(() => _isLoading = false);
        } else {
          _isLoading = false;
        }
      }
    }
  }

  Future<void> _loadTags({bool showError = true}) async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    if (!_isLoading) {
      setState(() => _isLoading = true);
    }
    try {
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      final tags = await _tagService.getAllTags(widget.mapId);
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      setState(() {
        _tags = tags;
      });
    } catch (e) {
      if (showError) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && generation == _loadGeneration) {
            _showErrorSnackBar('加载标签失败：${_formatErrorMessage(e)}');
          }
        });
      }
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

  static int _compareAreasByRecency(MapArea a, MapArea b) {
    if (a.updatedAt.isAfter(b.updatedAt)) return -1;
    if (a.updatedAt.isBefore(b.updatedAt)) return 1;
    if (a.createdAt.isAfter(b.createdAt)) return -1;
    if (a.createdAt.isBefore(b.createdAt)) return 1;
    return b.id.compareTo(a.id);
  }

  Future<List<AreaTemplateOption>> _loadAreaTemplateOptions() async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return const [];
    final areas =
        await isar.mapAreas.filter().mapIdEqualTo(widget.mapId).findAll();
    if (!mounted || !isar.isOpen || areas.isEmpty) return const [];

    final layerNameById = <int, String>{};
    for (final area in areas) {
      final layerId = area.layerId;
      if (layerId == null || layerNameById.containsKey(layerId)) continue;
      if (!isar.isOpen) return const [];
      final layer = await isar.mapLayers.get(layerId);
      if (layer != null) {
        layerNameById[layerId] = layer.name;
      }
    }

    final sorted = List<MapArea>.from(areas)..sort(_compareAreasByRecency);
    return sorted
        .map(
          (area) => AreaTemplateOption(
            areaId: area.id,
            label:
                '${area.name}${area.layerId != null ? " · ${layerNameById[area.layerId] ?? "未知楼层"}" : ""}',
          ),
        )
        .toList(growable: false);
  }

  Future<MapLayer?> _selectLayer(List<MapLayer> layers) async {
    if (!mounted || !_isCurrentRoute) return null;
    var isDialogClosing = false;
    return showDialog<MapLayer>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('选择楼层'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: layers
              .map(
                (l) => ListTile(
                  title: Text(l.name),
                  onTap: () {
                    if (!ctx.mounted ||
                        isDialogClosing ||
                        !(ModalRoute.of(ctx)?.isCurrent ?? true)) {
                      return;
                    }
                    isDialogClosing = true;
                    Navigator.pop(ctx, l);
                  },
                ),
              )
              .toList(),
        ),
      ),
    );
  }

  Future<MapArea?> _findLatestAreaForTag(
    int tagId, {
    int? layerId,
    bool matchLayer = false,
  }) async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen) return null;
    try {
      final areas = await isar.mapAreas
          .filter()
          .mapIdEqualTo(widget.mapId)
          .tagIdEqualTo(tagId)
          .findAll();
      final filtered = matchLayer
          ? areas.where((area) => area.layerId == layerId).toList()
          : areas;
      if (filtered.isEmpty) return null;
      filtered.sort(_compareAreasByRecency);
      return filtered.first;
    } on IsarError {
      if (isar.isOpen) rethrow;
      return null;
    }
  }

  Future<void> _openAreaDrawForTag(Tag tag, {MapArea? area}) async {
    final isar = ref.read(isarProvider);
    if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
    final gameMap = await isar.gameMaps.get(widget.mapId);
    if (gameMap == null || !mounted || !isar.isOpen || !_isCurrentRoute) return;

    await gameMap.layers.load();
    if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
    final layers = gameMap.layers.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    if (layers.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('当前地图没有楼层，无法编辑区域'),
        backgroundColor: Colors.red,
      ));
      return;
    }

    MapLayer? layer;
    if (area != null && area.layerId != null) {
      final matched = layers.where((l) => l.id == area.layerId);
      if (matched.isNotEmpty) layer = matched.first;
    }
    layer ??= layers.length == 1 ? layers.first : await _selectLayer(layers);
    if (layer == null || !mounted || !isar.isOpen || !_isCurrentRoute) return;
    final selectedLayer = layer;

    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) {
          final enableMultiLayer = tag.dimension == TagDimension.area;
          return AreaDrawScreen(
            gameMap: gameMap,
            layer: selectedLayer,
            area: area,
            existingTagId: enableMultiLayer ? tag.id : null,
            initialName: tag.name,
            initialColor: tag.colorValue,
            lockName: true,
          );
        },
      ),
    );
  }

  Future<void> _handleAreaTagPostSetup(
    Tag tag,
    Map<String, dynamic> dialogResult,
  ) async {
    if (tag.dimension != TagDimension.area) return;

    final setupMode = dialogResult['areaSetupMode'] as String? ?? 'none';
    if (setupMode == 'none') return;
    final continueEditAfterReuse =
        dialogResult['continueEditAfterReuse'] as bool? ?? false;

    if (!mounted || !ref.read(isarProvider).isOpen || !_isCurrentRoute) return;
    final isar = ref.read(isarProvider);
    final areaService = AreaService(isar);

    if (setupMode == 'reuse') {
      final sourceAreaId = dialogResult['sourceAreaId'] as int?;
      if (sourceAreaId == null) return;
      final sourceArea = await isar.mapAreas.get(sourceAreaId);
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      if (sourceArea == null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('所选区域模板不存在'),
          backgroundColor: Colors.red,
        ));
        return;
      }

      int? resolvedLayerId = sourceArea.layerId;
      if (resolvedLayerId == null) {
        final gameMap = await isar.gameMaps.get(widget.mapId);
        if (gameMap == null || !mounted || !isar.isOpen || !_isCurrentRoute) {
          return;
        }
        await gameMap.layers.load();
        if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
        final layers = gameMap.layers.toList()
          ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
        if (layers.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('当前地图没有楼层，无法复用区域'),
            backgroundColor: Colors.red,
          ));
          return;
        }
        final pickedLayer =
            layers.length == 1 ? layers.first : await _selectLayer(layers);
        if (pickedLayer == null || !mounted || !isar.isOpen || !_isCurrentRoute) {
          return;
        }
        resolvedLayerId = pickedLayer.id;
      }

      final sameLayerArea = await _findLatestAreaForTag(
        tag.id,
        layerId: resolvedLayerId,
        matchLayer: true,
      );
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      final MapArea targetArea;
      if (sameLayerArea != null) {
        await areaService.updateArea(
          area: sameLayerArea,
          name: tag.name,
          colorValue: tag.colorValue,
          strokes: sourceArea.strokes,
          layerId: resolvedLayerId,
        );
        targetArea = sameLayerArea;
      } else {
        targetArea = await areaService.createArea(
          name: tag.name,
          colorValue: tag.colorValue,
          strokes: sourceArea.strokes,
          mapId: widget.mapId,
          layerId: resolvedLayerId,
          existingTagId: tag.id,
        );
      }

      if (!mounted || !isar.isOpen) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('已复用区域数据'),
        duration: Duration(seconds: 1),
      ));
      if (continueEditAfterReuse && _isCurrentRoute) {
        await _openAreaDrawForTag(tag, area: targetArea);
      }
      return;
    }

    if (setupMode == 'edit') {
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      final latestArea = await _findLatestAreaForTag(tag.id);
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      await _openAreaDrawForTag(tag, area: latestArea);
    }
  }

  String _formatErrorMessage(Object error) {
    if (error is StateError) return error.message;
    return '$error';
  }

  void _showErrorSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red),
    );
  }

  Future<void> _createTag() async {
    final isar = ref.read(isarProvider);
    if (!mounted ||
        _isLoading ||
        _isHandlingTagDialog ||
        !isar.isOpen ||
        !_isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingTagDialog = true);
    try {
      final templateOptions = await _loadAreaTemplateOptions();
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      final result = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) => TagEditDialog(areaTemplateOptions: templateOptions),
      );
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      if (result != null && result['action'] == 'save') {
        var tagCreated = false;
        try {
          final createdTag = await _tagService.createTag(
            widget.mapId,
            result['name'],
            result['color'],
            dimension: result['dimension'],
          );
          tagCreated = true;
          if (!mounted || !isar.isOpen) return;
          await _handleAreaTagPostSetup(createdTag, result);
          if (!mounted || !isar.isOpen) return;
          sendOverlayCommand('reload_data');
          await _loadTags();
        } catch (e) {
          if (!isar.isOpen) return;
          if (tagCreated) {
            if (mounted && isar.isOpen) {
              sendOverlayCommand('reload_data');
            }
            await _loadTags(showError: false);
          }
          _showErrorSnackBar(_formatErrorMessage(e));
        }
      }
    } catch (e) {
      if (!isar.isOpen) return;
      _showErrorSnackBar(_formatErrorMessage(e));
    } finally {
      if (mounted) {
        setState(() => _isHandlingTagDialog = false);
      } else {
        _isHandlingTagDialog = false;
      }
    }
  }

  Future<void> _editTag(Tag tag) async {
    final isar = ref.read(isarProvider);
    if (!mounted ||
        _isLoading ||
        _isHandlingTagDialog ||
        !isar.isOpen ||
        !_isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingTagDialog = true);
    try {
      // 允许编辑系统标签，但提示可能会影响默认逻辑
      final templateOptions = await _loadAreaTemplateOptions();
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      final result = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) => TagEditDialog(
          initialName: tag.name,
          initialColor: tag.colorValue,
          initialDimension: tag.dimension,
          areaTemplateOptions: templateOptions,
        ),
      );
      if (!mounted || !isar.isOpen || result == null || !_isCurrentRoute) {
        return;
      }
      if (result['action'] == 'delete') {
        await _performDeleteTag(tag);
        return;
      }
      if (result['action'] == 'save') {
        final draftTag = Tag(
          tagUuid: tag.tagUuid,
          name: result['name'],
          colorValue: result['color'],
          dimension: result['dimension'],
          groupName: tag.groupName,
          isSystem: tag.isSystem,
          sortOrder: tag.sortOrder,
          mapId: tag.mapId,
          updated: tag.updatedAt,
        )..id = tag.id;
        var updatedInDb = false;
        try {
          await _tagService.updateTag(draftTag);
          updatedInDb = true;
          if (!mounted || !isar.isOpen) return;
          await _handleAreaTagPostSetup(draftTag, result);
          if (!mounted || !isar.isOpen) return;
          sendOverlayCommand('reload_data');
          await _loadTags();
        } catch (e) {
          if (!isar.isOpen) return;
          if (updatedInDb && mounted && isar.isOpen) {
            sendOverlayCommand('reload_data');
          }
          await _loadTags(showError: false);
          _showErrorSnackBar(_formatErrorMessage(e));
        }
      }
    } catch (e) {
      if (!isar.isOpen) return;
      _showErrorSnackBar(_formatErrorMessage(e));
    } finally {
      if (mounted) {
        setState(() => _isHandlingTagDialog = false);
      } else {
        _isHandlingTagDialog = false;
      }
    }
  }

  Future<void> _deleteTag(Tag tag) async {
    final isar = ref.read(isarProvider);
    if (!mounted ||
        _isLoading ||
        _isHandlingTagDialog ||
        !isar.isOpen ||
        !_isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingTagDialog = true);
    try {
      await _performDeleteTag(tag);
    } finally {
      if (mounted) {
        setState(() => _isHandlingTagDialog = false);
      } else {
        _isHandlingTagDialog = false;
      }
    }
  }

  Future<void> _performDeleteTag(Tag tag) async {
    final isar = ref.read(isarProvider);
    if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
    try {
      final relatedAreaCount =
          await isar.mapAreas.filter().tagIdEqualTo(tag.id).count();
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;

      final result = await showDeleteTagConfirmDialog(
        context,
        tag,
        relatedAreaCount,
      );
      if (!mounted || !isar.isOpen || !_isCurrentRoute) return;
      if (result?['confirm'] == true) {
        await _tagService.deleteTag(
          tag.id,
          deleteRelatedAreas: result?['deleteRelatedAreas'] == true,
        );
        if (!mounted || !isar.isOpen) return;
        sendOverlayCommand('reload_data');
        await _loadTags();
      }
    } catch (e) {
      if (!isar.isOpen) return;
      await _loadTags(showError: false);
      _showErrorSnackBar('删除标签失败：${_formatErrorMessage(e)}');
    }
  }

  Future<void> _renameGroup(int dimension) async {
    final isar = ref.read(isarProvider);
    if (!mounted ||
        _isLoading ||
        _isHandlingTagDialog ||
        !isar.isOpen ||
        !_isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingTagDialog = true);
    try {
      final result = await showRenameTagGroupDialog(context, dimension);
      if (!mounted || !isar.isOpen || result == null || !_isCurrentRoute) {
        return;
      }
      try {
        await _tagService.saveCustomDimensionName(dimension, result);
        if (!mounted || !isar.isOpen) return;
        sendOverlayCommand('reload_data');
        setState(() {});
      } catch (e) {
        _showErrorSnackBar('重命名分组失败：${_formatErrorMessage(e)}');
      }
    } finally {
      if (mounted) {
        setState(() => _isHandlingTagDialog = false);
      } else {
        _isHandlingTagDialog = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.mapName} - 标签管理'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: (_isLoading || _isHandlingTagDialog) ? null : _createTag,
            tooltip: '新建标签',
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _tags.isEmpty
              ? const Center(
                  child: Text('暂无标签', style: TextStyle(color: Colors.grey)),
                )
              : TagGroupList(
                  tags: _tags,
                  onRenameGroup: _renameGroup,
                  onEditTag: _editTag,
                  onDeleteTag: _deleteTag,
                ),
    );
  }
}
