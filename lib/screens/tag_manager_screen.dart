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
import '../utils/dialog_route_guards.dart';
import '../utils/isar_lifecycle_guards.dart';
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

  @override
  void initState() {
    super.initState();
    _tagService = TagService(ref.read(isarProvider));
    _loadTags(initializeSystemTags: true);
  }

  Future<void> _loadTags({
    bool initializeSystemTags = false,
    bool showError = true,
  }) async {
    if (!mounted) return;
    final generation = ++_loadGeneration;
    if (!_isLoading) {
      setState(() => _isLoading = true);
    }
    try {
      final isar = ref.read(isarProvider);
      if (!isar.isOpen) return;
      if (initializeSystemTags) {
        await _tagService.initializeSystemTags(widget.mapId, widget.mapName);
        if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      }
      final tags = await _tagService.getAllTags(widget.mapId);
      if (!mounted || generation != _loadGeneration || !isar.isOpen) return;
      setState(() => _tags = tags);
    } catch (e) {
      if (showError) {
        final prefix = initializeSystemTags ? '初始化标签失败' : '加载标签失败';
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && generation == _loadGeneration) {
            _showErrorSnackBar('$prefix：${_formatErrorMessage(e)}');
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

    final sorted = List<MapArea>.from(areas)..sort(compareMapAreasByRecency);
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

  Future<({GameMap gameMap, List<MapLayer> layers})?> _loadMapWithSortedLayers(
    Isar isar, {
    required String emptyMessage,
  }) async {
    final gameMap = await isar.gameMaps.get(widget.mapId);
    if (gameMap == null ||
        !mounted ||
        !isar.isOpen ||
        !context.isCurrentRoute) {
      return null;
    }
    await gameMap.layers.load();
    if (!mounted || !isar.isOpen || !context.isCurrentRoute) return null;
    final layers = gameMap.layers.toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    if (layers.isEmpty) {
      _showErrorSnackBar(emptyMessage);
      return null;
    }
    return (gameMap: gameMap, layers: layers);
  }

  Future<MapArea?> _findLatestAreaForTag(
    int tagId, {
    int? layerId,
    bool matchLayer = false,
  }) {
    final isar = ref.read(isarProvider);
    return runIsarGuarded<MapArea?>(
      isar,
      () async {
        final areas = await isar.mapAreas
            .filter()
            .mapIdEqualTo(widget.mapId)
            .tagIdEqualTo(tagId)
            .findAll();
        final filtered = matchLayer
            ? areas.where((area) => area.layerId == layerId).toList()
            : areas;
        if (filtered.isEmpty) return null;
        filtered.sort(compareMapAreasByRecency);
        return filtered.first;
      },
      onClosed: () => null,
    );
  }

  Future<void> _openAreaDrawForTag(Tag tag, {MapArea? area}) async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen || !context.isCurrentRoute) return;
    final loaded = await _loadMapWithSortedLayers(
      isar,
      emptyMessage: '当前地图没有楼层，无法编辑区域',
    );
    if (loaded == null || !mounted) return;
    final gameMap = loaded.gameMap;
    final layers = loaded.layers;

    MapLayer? layer;
    if (area != null && area.layerId != null) {
      final matched = layers.where((l) => l.id == area.layerId);
      if (matched.isNotEmpty) layer = matched.first;
    }
    layer ??= await pickOrDefaultMapLayer(context, layers);
    if (layer == null || !mounted || !isar.isOpen || !context.isCurrentRoute) {
      return;
    }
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

    if (!ref.read(isarProvider).isOpen || !context.isCurrentRoute) return;
    final isar = ref.read(isarProvider);
    final areaService = AreaService(isar);

    if (setupMode == 'reuse') {
      final sourceAreaId = dialogResult['sourceAreaId'] as int?;
      if (sourceAreaId == null) return;
      final sourceArea = await isar.mapAreas.get(sourceAreaId);
      if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
      if (sourceArea == null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('所选区域模板不存在'),
          backgroundColor: Colors.red,
        ));
        return;
      }

      int? resolvedLayerId = sourceArea.layerId;
      if (resolvedLayerId == null) {
        final loaded = await _loadMapWithSortedLayers(
          isar,
          emptyMessage: '当前地图没有楼层，无法复用区域',
        );
        if (loaded == null || !mounted) return;
        final pickedLayer = await pickOrDefaultMapLayer(context, loaded.layers);
        if (pickedLayer == null ||
            !mounted ||
            !isar.isOpen ||
            !context.isCurrentRoute) {
          return;
        }
        resolvedLayerId = pickedLayer.id;
      }

      final sameLayerArea = await _findLatestAreaForTag(
        tag.id,
        layerId: resolvedLayerId,
        matchLayer: true,
      );
      if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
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
      if (continueEditAfterReuse && context.isCurrentRoute) {
        await _openAreaDrawForTag(tag, area: targetArea);
      }
      return;
    }

    if (setupMode == 'edit') {
      if (!isar.isOpen || !context.isCurrentRoute) return;
      final latestArea = await _findLatestAreaForTag(tag.id);
      if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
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

  Future<void> _runTagDialogAction(
    Future<void> Function(Isar isar) action,
  ) async {
    final isar = ref.read(isarProvider);
    if (_isLoading ||
        _isHandlingTagDialog ||
        !isar.isOpen ||
        !context.isCurrentRoute) {
      return;
    }
    setState(() => _isHandlingTagDialog = true);
    try {
      await action(isar);
    } finally {
      if (mounted) {
        setState(() => _isHandlingTagDialog = false);
      } else {
        _isHandlingTagDialog = false;
      }
    }
  }

  Future<void> _persistTagAndHandlePostSetup(
    Isar isar, {
    required Map<String, dynamic> dialogResult,
    required Future<Tag> Function() persistTag,
    required bool reloadOnErrorBeforePersist,
  }) async {
    var persisted = false;
    try {
      final savedTag = await persistTag();
      persisted = true;
      if (!mounted || !isar.isOpen) return;
      await _handleAreaTagPostSetup(savedTag, dialogResult);
      if (!mounted || !isar.isOpen) return;
      sendOverlayCommand('reload_data');
      await _loadTags();
    } catch (e) {
      if (!isar.isOpen) return;
      if (persisted && mounted) {
        sendOverlayCommand('reload_data');
      }
      if (persisted || reloadOnErrorBeforePersist) {
        await _loadTags(showError: false);
      }
      _showErrorSnackBar(_formatErrorMessage(e));
    }
  }

  Future<void> _createTag() => _runTagDialogAction((isar) async {
        try {
          final templateOptions = await _loadAreaTemplateOptions();
          if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
          final result = await showDialog<Map<String, dynamic>>(
            context: context,
            builder: (_) => TagEditDialog(areaTemplateOptions: templateOptions),
          );
          if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
          if (result != null && result['action'] == 'save') {
            await _persistTagAndHandlePostSetup(
              isar,
              dialogResult: result,
              persistTag: () => _tagService.createTag(
                widget.mapId,
                result['name'],
                result['color'],
                dimension: result['dimension'],
              ),
              reloadOnErrorBeforePersist: false,
            );
          }
        } catch (e) {
          if (!isar.isOpen) return;
          _showErrorSnackBar(_formatErrorMessage(e));
        }
      });

  Future<void> _editTag(Tag tag) => _runTagDialogAction((isar) async {
        try {
          // 允许编辑系统标签，但提示可能会影响默认逻辑
          final templateOptions = await _loadAreaTemplateOptions();
          if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
          final result = await showDialog<Map<String, dynamic>>(
            context: context,
            builder: (_) => TagEditDialog(
              initialName: tag.name,
              initialColor: tag.colorValue,
              initialDimension: tag.dimension,
              areaTemplateOptions: templateOptions,
            ),
          );
          if (!mounted ||
              !isar.isOpen ||
              result == null ||
              !context.isCurrentRoute) {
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
            await _persistTagAndHandlePostSetup(
              isar,
              dialogResult: result,
              persistTag: () async {
                await _tagService.updateTag(draftTag);
                return draftTag;
              },
              reloadOnErrorBeforePersist: true,
            );
          }
        } catch (e) {
          if (!isar.isOpen) return;
          _showErrorSnackBar(_formatErrorMessage(e));
        }
      });

  Future<void> _deleteTag(Tag tag) =>
      _runTagDialogAction((_) => _performDeleteTag(tag));

  Future<void> _performDeleteTag(Tag tag) async {
    final isar = ref.read(isarProvider);
    if (!isar.isOpen || !context.isCurrentRoute) return;
    try {
      final relatedAreaCount =
          await isar.mapAreas.filter().tagIdEqualTo(tag.id).count();
      if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;

      final result = await showDeleteTagConfirmDialog(
        context,
        tag,
        relatedAreaCount,
      );
      if (!mounted || !isar.isOpen || !context.isCurrentRoute) return;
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

  Future<void> _renameGroup(int dimension) => _runTagDialogAction((isar) async {
        final result = await showRenameTagGroupDialog(context, dimension);
        if (!mounted ||
            !isar.isOpen ||
            result == null ||
            !context.isCurrentRoute) {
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
      });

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
