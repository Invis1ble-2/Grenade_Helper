import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import '../../main.dart';
import '../../models.dart';
import '../../providers.dart';
import '../../services/data/package_sync_helpers.dart';
import '../../services/data_service.dart';
import '../../services/lan_sync/lan_sync_local_store.dart';
import '../../widgets/grenade_type_icon.dart';
import '../area_draw/area_draw_models.dart';
import 'map_clustering.dart';
import 'map_markers_and_lines.dart';

// 同步平移爆点区域笔画坐标并限制在 0..1 区间
String? translateImpactAreaStrokes(String? strokesJson, double dx, double dy) {
  if (strokesJson == null || strokesJson.isEmpty) return strokesJson;
  if (dx.abs() < 1e-9 && dy.abs() < 1e-9) return strokesJson;
  final decoded = AreaDrawCodec.decodeStrokes(strokesJson);
  if (decoded.isEmpty) return strokesJson;
  final shifted = decoded
      .map(
        (stroke) => DrawStroke(
          points: stroke.points
              .map(
                (pt) => Offset(
                  (pt.dx + dx).clamp(0.0, 1.0),
                  (pt.dy + dy).clamp(0.0, 1.0),
                ),
              )
              .toList(growable: false),
          widthRatio: stroke.widthRatio,
          isEraser: stroke.isEraser,
          isShape: stroke.isShape,
          shapeType: stroke.shapeType,
          center: stroke.center == null
              ? null
              : Offset(
                  (stroke.center!.dx + dx).clamp(0.0, 1.0),
                  (stroke.center!.dy + dy).clamp(0.0, 1.0),
                ),
          isSquare: stroke.isSquare,
        ),
      )
      .toList(growable: false);
  return AreaDrawCodec.encodeStrokes(shifted);
}

// 已删除空爆点分组的墓碑快照数据
typedef DeletedImpactGroupSnapshot = ({
  String mapName,
  String layerName,
  int type,
  String name,
  double impactXRatio,
  double impactYRatio,
});

// 事务内清理已孤立且原处无其他爆点的空分组并返回待写墓碑快照
Future<DeletedImpactGroupSnapshot?> detachAndDeleteEmptyImpactGroupInTxn(
  Isar isar,
  int groupId,
) async {
  final oldGroup = await isar.impactGroups.get(groupId);
  if (oldGroup == null) return null;
  final memberCount =
      await isar.grenades.filter().impactGroupIdEqualTo(groupId).count();
  if (memberCount > 0) return null;
  final layerGrenades = await isar.grenades
      .filter()
      .layer((q) => q.idEqualTo(oldGroup.layerId))
      .findAll();
  final hasPointAtOld = layerGrenades.any((g) {
    if (g.type == GrenadeType.wallbang) return false;
    final gx = g.impactXRatio;
    final gy = g.impactYRatio;
    if (gx == null || gy == null) return false;
    final dx = gx - oldGroup.impactXRatio;
    final dy = gy - oldGroup.impactYRatio;
    return dx * dx + dy * dy < 0.02 * 0.02;
  });
  if (hasPointAtOld) return null;
  DeletedImpactGroupSnapshot? snapshot;
  final layer = await isar.mapLayers.get(oldGroup.layerId);
  if (layer != null) {
    await layer.map.load();
    final map = layer.map.value;
    if (map != null) {
      snapshot = (
        mapName: map.name,
        layerName: layer.name,
        type: oldGroup.type,
        name: oldGroup.name,
        impactXRatio: oldGroup.impactXRatio,
        impactYRatio: oldGroup.impactYRatio,
      );
    }
  }
  await isar.impactGroups.delete(oldGroup.id);
  return snapshot;
}

// 构建单条爆点分组删除同步墓碑条目
LanSyncEntityTombstoneEntry buildImpactGroupTombstoneEntry({
  required String mapName,
  required String layerName,
  required int type,
  required String name,
  required double impactXRatio,
  required double impactYRatio,
  required int deletedAtMs,
}) {
  final entityKey = buildImpactGroupTombstoneKey(
    mapName: mapName,
    layerName: layerName,
    type: type,
    name: name,
    impactXRatio: impactXRatio,
    impactYRatio: impactYRatio,
  );
  return LanSyncEntityTombstoneEntry(
    entityType: LanSyncEntityTombstoneType.impactGroup,
    entityKey: entityKey,
    mapName: mapName,
    deletedAt: deletedAtMs,
    payload: {
      'name': name,
      'layerName': layerName,
      'type': type,
      'impactXRatio': impactXRatio,
      'impactYRatio': impactYRatio,
    },
  );
}

// 为事务内删除的空爆点分组写入同步墓碑
Future<void> recordDeletedImpactGroupTombstone(
  DeletedImpactGroupSnapshot snapshot, {
  DateTime? deletedAt,
}) async {
  await LanSyncLocalStore().upsertEntityTombstones([
    buildImpactGroupTombstoneEntry(
      mapName: snapshot.mapName,
      layerName: snapshot.layerName,
      type: snapshot.type,
      name: snapshot.name,
      impactXRatio: snapshot.impactXRatio,
      impactYRatio: snapshot.impactYRatio,
      deletedAtMs: (deletedAt ?? DateTime.now()).millisecondsSinceEpoch,
    ),
  ]);
}

bool isGrenadeUnassignedToGroup(Grenade g, Set<int> validGroupIds) =>
    g.impactGroupId == null || !validGroupIds.contains(g.impactGroupId);

// 优先保留当前簇成员绑定的同层分组，未被他簇占用的空分组按距离保留
Future<List<ImpactGroup>> loadImpactGroups(
  Isar isar,
  GrenadeCluster? cluster,
  int? layerId, {
  double threshold = 0.02,
}) async {
  if (cluster == null || layerId == null) return [];
  final allGroups =
      await isar.impactGroups.filter().layerIdEqualTo(layerId).findAll();
  if (allGroups.isEmpty) return [];
  final clusterGrenadeIds = cluster.grenades.map((g) => g.id).toSet();
  final referencedIds =
      cluster.grenades.map((g) => g.impactGroupId).whereType<int>().toSet();
  final layerGrenades =
      await isar.grenades.filter().layer((q) => q.idEqualTo(layerId)).findAll();
  final otherOccupiedGroupIds = <int>{};
  for (final g in layerGrenades) {
    if (clusterGrenadeIds.contains(g.id)) continue;
    final groupId = g.impactGroupId;
    if (groupId != null) {
      otherOccupiedGroupIds.add(groupId);
    }
  }
  final thresholdSq = threshold * threshold;
  return allGroups.where((g) {
    if (referencedIds.contains(g.id)) return true;
    if (otherOccupiedGroupIds.contains(g.id)) return false;
    final dx = (g.impactXRatio - cluster.xRatio).abs();
    final dy = (g.impactYRatio - cluster.yRatio).abs();
    return (dx * dx + dy * dy) < thresholdSq;
  }).toList();
}

class MapImpactTypeSelector extends ConsumerWidget {
  final Map<int, List<Grenade>> typeGroups;
  final GrenadeCluster? cluster;
  final int? layerId;
  final bool isEditMode;
  final bool useLegacyMarkers;
  final List<ImpactGroup>? customGroups;
  final void Function(void Function())? setPanelState;
  final void Function(int? groupId, int? typeFilter) onSelectImpactFilter;
  final Future<void> Function(
    ImpactGroup group,
    List<Grenade> grenades,
    void Function(void Function())? setPanelState,
  ) onOpenGroupImpactAreaDrawing;
  final VoidCallback onParentRefresh;

  const MapImpactTypeSelector({
    super.key,
    required this.typeGroups,
    required this.cluster,
    required this.layerId,
    required this.isEditMode,
    required this.useLegacyMarkers,
    this.customGroups,
    required this.setPanelState,
    required this.onSelectImpactFilter,
    required this.onOpenGroupImpactAreaDrawing,
    required this.onParentRefresh,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isar = ref.read(isarProvider);
    if (customGroups != null) {
      return _buildContent(context, isar, customGroups!);
    }
    return FutureBuilder<List<ImpactGroup>>(
      future: loadImpactGroups(isar, cluster, layerId),
      builder: (context, snapshot) =>
          _buildContent(context, isar, snapshot.data ?? []),
    );
  }

  Widget _buildContent(
    BuildContext context,
    Isar isar,
    List<ImpactGroup> resolvedGroups,
  ) {
    final validGroupIds = resolvedGroups.map((g) => g.id).toSet();
    final allGrenades = typeGroups.values.expand((e) => e).toList();
    final unassignedGrenades = allGrenades
        .where((g) => isGrenadeUnassignedToGroup(g, validGroupIds))
        .toList();

    if (resolvedGroups.isEmpty && unassignedGrenades.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.folder_open,
                  size: 48, color: Colors.purpleAccent.withValues(alpha: 0.5)),
              const SizedBox(height: 12),
              Text("暂无分组和道具",
                  style: TextStyle(
                      color: Theme.of(context).textTheme.bodySmall?.color,
                      fontSize: 14)),
              const SizedBox(height: 8),
              Text("点击右上角 + 按钮创建分组或添加道具",
                  style: TextStyle(
                      color: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.color
                          ?.withValues(alpha: 0.6),
                      fontSize: 12)),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        if (unassignedGrenades.isNotEmpty || resolvedGroups.isEmpty)
          ListTile(
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Colors.grey.withValues(alpha: 0.2),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.grey, width: 2),
              ),
              child: const Icon(Icons.inbox, size: 20, color: Colors.grey),
            ),
            title: const Text("未分类",
                style: TextStyle(
                    color: Colors.grey,
                    fontWeight: FontWeight.bold,
                    fontSize: 14)),
            subtitle: Text("${unassignedGrenades.length} 个投掷点",
                style: TextStyle(
                    color: Theme.of(context).textTheme.bodySmall?.color,
                    fontSize: 12)),
            trailing: Icon(Icons.chevron_right,
                color: Colors.grey.withValues(alpha: 0.7)),
            onTap: () {
              onSelectImpactFilter(-1, null);
              setPanelState?.call(() {});
            },
          ),
        if (resolvedGroups.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Container(
                    width: 20,
                    height: 1,
                    color: Colors.purpleAccent.withValues(alpha: 0.5)),
                const SizedBox(width: 8),
                Text("自定义分组",
                    style: TextStyle(
                        color: Colors.purpleAccent.withValues(alpha: 0.8),
                        fontSize: 12,
                        fontWeight: FontWeight.w500)),
                const SizedBox(width: 8),
                Expanded(
                    child: Container(
                        height: 1,
                        color: Colors.purpleAccent.withValues(alpha: 0.5))),
              ],
            ),
          ),
        ...resolvedGroups.map((group) {
          final typeColor = mapGroupTypeColor(group.type);
          final groupGrenades =
              allGrenades.where((g) => g.impactGroupId == group.id).toList();

          return ListTile(
            leading: Container(
              width: 40,
              height: 40,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.purpleAccent.withValues(alpha: 0.2),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.purpleAccent, width: 2),
              ),
              child: GrenadeTypeIcon(
                type: group.type,
                size: useLegacyMarkers ? 21 : 26,
                color: typeColor,
              ),
            ),
            title: Text(group.name,
                style: const TextStyle(
                    color: Colors.purpleAccent,
                    fontWeight: FontWeight.bold,
                    fontSize: 14)),
            subtitle: Text(
                "${mapTypeName(group.type)} · ${groupGrenades.length} 个投掷点",
                style: TextStyle(
                    color: Theme.of(context).textTheme.bodySmall?.color,
                    fontSize: 12)),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if ((group.type == GrenadeType.smoke ||
                        group.type == GrenadeType.molotov) &&
                    layerId != null &&
                    isEditMode)
                  IconButton(
                    onPressed: () {
                      if (groupGrenades.isEmpty) {
                        ScaffoldMessenger.of(context).hideCurrentSnackBar();
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('该分组暂无道具，请先往分组分配道具后再绘制爆点区域'),
                            backgroundColor: Colors.orange,
                            behavior: SnackBarBehavior.floating,
                            duration: Duration(seconds: 2),
                          ),
                        );
                        return;
                      }
                      onOpenGroupImpactAreaDrawing(
                        group,
                        groupGrenades,
                        setPanelState,
                      );
                    },
                    icon: const Icon(Icons.brush),
                    color: Colors.amber,
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    tooltip: "绘制分组爆点范围",
                  ),
                if (isEditMode)
                  IconButton(
                    onPressed: () => showAssignGrenadesToGroupDialog(
                      context: context,
                      isar: isar,
                      group: group,
                      allGrenades: allGrenades,
                      useLegacyMarkers: useLegacyMarkers,
                      setPanelState: setPanelState,
                      onSaved: onParentRefresh,
                    ),
                    icon: const Icon(Icons.playlist_add),
                    color: Colors.amber,
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    tooltip: "分类投掷点",
                  ),
                if (isEditMode)
                  IconButton(
                    onPressed: () => deleteImpactGroup(
                      context: context,
                      isar: isar,
                      group: group,
                      setPanelState: setPanelState,
                      onDeleted: onParentRefresh,
                    ),
                    icon: const Icon(Icons.delete_outline),
                    color: Colors.red.withValues(alpha: 0.7),
                    iconSize: 18,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    tooltip: "删除分组",
                  ),
                Icon(Icons.chevron_right,
                    color: Colors.purpleAccent.withValues(alpha: 0.7)),
              ],
            ),
            onTap: () {
              onSelectImpactFilter(group.id, group.type);
              setPanelState?.call(() {});
            },
          );
        }),
      ],
    );
  }
}

class _MapImpactTypeChip extends StatelessWidget {
  final int type;
  final int selectedType;
  final ValueChanged<int> onTap;

  const _MapImpactTypeChip({
    required this.type,
    required this.selectedType,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isSelected = type == selectedType;
    final name = mapTypeName(type);
    final typeColor = mapGroupTypeColor(type);

    return GestureDetector(
      onTap: () => onTap(type),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected
              ? typeColor.withValues(alpha: 0.3)
              : Colors.black.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected ? typeColor : Colors.grey.withValues(alpha: 0.5),
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            GrenadeTypeIcon(type: type, size: 19, color: typeColor),
            const SizedBox(width: 6),
            Text(name,
                style: TextStyle(
                    color: typeColor,
                    fontWeight:
                        isSelected ? FontWeight.bold : FontWeight.normal,
                    fontSize: 13)),
          ],
        ),
      ),
    );
  }
}

void showAddImpactGroupDialog({
  required BuildContext context,
  required Isar isar,
  required GrenadeCluster cluster,
  required int layerId,
  required void Function(void Function()) setPanelState,
  required VoidCallback onCreated,
}) {
  showDialog(
    context: context,
    builder: (_) => _AddImpactGroupDialog(
      isar: isar,
      cluster: cluster,
      layerId: layerId,
      setPanelState: setPanelState,
      onCreated: onCreated,
    ),
  );
}

class _AddImpactGroupDialog extends StatefulWidget {
  final Isar isar;
  final GrenadeCluster cluster;
  final int layerId;
  final void Function(void Function()) setPanelState;
  final VoidCallback onCreated;

  const _AddImpactGroupDialog({
    required this.isar,
    required this.cluster,
    required this.layerId,
    required this.setPanelState,
    required this.onCreated,
  });

  @override
  State<_AddImpactGroupDialog> createState() => _AddImpactGroupDialogState();
}

class _AddImpactGroupDialogState extends State<_AddImpactGroupDialog> {
  final TextEditingController _nameController = TextEditingController();
  int _selectedType = GrenadeType.smoke;
  String? _errorText;
  bool _isSubmitting = false;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _errorText = "请输入分组名称");
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final normalizedName = normalizeImpactGroupName(name);
      final currentGroups = await loadImpactGroups(
        widget.isar,
        widget.cluster,
        widget.layerId,
      );
      if (currentGroups.any((g) =>
          g.type == _selectedType &&
          normalizeImpactGroupName(g.name) == normalizedName)) {
        if (mounted) {
          setState(() {
            _errorText = "该爆点下分组名称已存在";
            _isSubmitting = false;
          });
        }
        return;
      }
      final group = ImpactGroup(
        name: name,
        type: _selectedType,
        impactXRatio: widget.cluster.xRatio,
        impactYRatio: widget.cluster.yRatio,
        layerId: widget.layerId,
        updated: DateTime.now(),
      );
      await widget.isar.writeTxn(() async {
        await widget.isar.impactGroups.put(group);
      });
      sendOverlayCommand('reload_data');
      if (mounted) Navigator.pop(context);
      widget.setPanelState(() {});
      widget.onCreated();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _errorText = '创建失败: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: Theme.of(context).colorScheme.surface,
      title: Row(
        children: [
          const Icon(Icons.add_circle, color: Colors.purpleAccent),
          const SizedBox(width: 8),
          Text("添加爆点分组",
              style: TextStyle(
                  color: Theme.of(context).textTheme.bodyLarge?.color)),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text("选择道具类型",
              style: TextStyle(
                  color: Theme.of(context).textTheme.bodySmall?.color,
                  fontSize: 12)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                  child: _MapImpactTypeChip(
                      type: GrenadeType.smoke,
                      selectedType: _selectedType,
                      onTap: (type) {
                        if (_isSubmitting) return;
                        setState(() {
                          _selectedType = type;
                          _errorText = null;
                        });
                      })),
              const SizedBox(width: 8),
              Expanded(
                  child: _MapImpactTypeChip(
                      type: GrenadeType.flash,
                      selectedType: _selectedType,
                      onTap: (type) {
                        if (_isSubmitting) return;
                        setState(() {
                          _selectedType = type;
                          _errorText = null;
                        });
                      })),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                  child: _MapImpactTypeChip(
                      type: GrenadeType.molotov,
                      selectedType: _selectedType,
                      onTap: (type) {
                        if (_isSubmitting) return;
                        setState(() {
                          _selectedType = type;
                          _errorText = null;
                        });
                      })),
              const SizedBox(width: 8),
              Expanded(
                  child: _MapImpactTypeChip(
                      type: GrenadeType.he,
                      selectedType: _selectedType,
                      onTap: (type) {
                        if (_isSubmitting) return;
                        setState(() {
                          _selectedType = type;
                          _errorText = null;
                        });
                      })),
            ],
          ),
          const SizedBox(height: 16),
          Text("分组名称",
              style: TextStyle(
                  color: Theme.of(context).textTheme.bodySmall?.color,
                  fontSize: 12)),
          const SizedBox(height: 8),
          TextField(
            controller: _nameController,
            enabled: !_isSubmitting,
            decoration: InputDecoration(
              hintText: "例如: 烟雾1、A点闪等",
              errorText: _errorText,
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            autofocus: true,
            onChanged: (_) {
              if (_errorText != null) {
                setState(() => _errorText = null);
              }
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.pop(context),
          child: const Text("取消"),
        ),
        ElevatedButton(
          onPressed: _isSubmitting ? null : _submit,
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.purpleAccent,
            foregroundColor: Colors.white,
          ),
          child: const Text("创建"),
        ),
      ],
    );
  }
}

void showAssignGrenadesToGroupDialog({
  required BuildContext context,
  required Isar isar,
  required ImpactGroup group,
  required List<Grenade> allGrenades,
  required bool useLegacyMarkers,
  required void Function(void Function())? setPanelState,
  required VoidCallback onSaved,
}) {
  final eligibleGrenades =
      allGrenades.where((g) => g.type == group.type).toList();
  final assignedIds = eligibleGrenades
      .where((g) => g.impactGroupId == group.id)
      .map((g) => g.id)
      .toSet();
  Set<int> selectedIds = Set.from(assignedIds);
  bool isSubmitting = false;

  showDialog(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) => AlertDialog(
        backgroundColor: Theme.of(ctx).colorScheme.surface,
        title: Row(
          children: [
            const Icon(Icons.playlist_add, color: Colors.amber),
            const SizedBox(width: 8),
            Expanded(
              child: Text("分类投掷点到 \"${group.name}\"",
                  style: TextStyle(
                      color: Theme.of(ctx).textTheme.bodyLarge?.color,
                      fontSize: 16),
                  overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
        content: SizedBox(
          width: double.maxFinite,
          height: 300,
          child: eligibleGrenades.isEmpty
              ? Center(
                  child: Text("没有 ${mapTypeName(group.type)} 类型的投掷点",
                      style: TextStyle(
                          color: Theme.of(ctx).textTheme.bodySmall?.color)),
                )
              : ListView.builder(
                  itemCount: eligibleGrenades.length,
                  itemBuilder: (ctx, index) {
                    final g = eligibleGrenades[index];
                    final isSelected = selectedIds.contains(g.id);
                    final typeColor = mapGroupTypeColor(g.type);

                    return CheckboxListTile(
                      value: isSelected,
                      onChanged: (val) {
                        setDialogState(() {
                          if (val == true) {
                            selectedIds.add(g.id);
                          } else {
                            selectedIds.remove(g.id);
                          }
                        });
                      },
                      activeColor: Colors.purpleAccent,
                      title: Text(g.title,
                          style: TextStyle(
                              color: Theme.of(ctx).textTheme.bodyLarge?.color,
                              fontSize: 14),
                          overflow: TextOverflow.ellipsis),
                      subtitle: Text(mapTypeName(g.type),
                          style: TextStyle(color: typeColor, fontSize: 12)),
                      secondary: Container(
                        width: 30,
                        height: 30,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: typeColor.withValues(alpha: 0.2),
                          shape: BoxShape.circle,
                          border: Border.all(color: typeColor, width: 1.5),
                        ),
                        child: GrenadeTypeIcon(
                          type: g.type,
                          size: useLegacyMarkers ? 15 : 20,
                          color: typeColor,
                        ),
                      ),
                      dense: true,
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: isSubmitting ? null : () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          ElevatedButton(
            onPressed: isSubmitting
                ? null
                : () async {
                    if (isSubmitting) return;
                    setDialogState(() => isSubmitting = true);
                    try {
                      var hasChanges = false;
                      await isar.writeTxn(() async {
                        final now = DateTime.now();
                        for (final g in eligibleGrenades) {
                          final fresh = await isar.grenades.get(g.id);
                          if (fresh == null) continue;
                          final targetGroupId = selectedIds.contains(g.id)
                              ? group.id
                              : (fresh.impactGroupId == group.id
                                  ? null
                                  : fresh.impactGroupId);
                          if (fresh.impactGroupId != targetGroupId) {
                            fresh.impactGroupId = targetGroupId;
                            fresh.updatedAt = now;
                            fresh.hasLocalEdits = true;
                            await isar.grenades.put(fresh);
                            g.impactGroupId = targetGroupId;
                            g.updatedAt = now;
                            g.hasLocalEdits = true;
                            hasChanges = true;
                          }
                        }
                      });
                      if (hasChanges) {
                        sendOverlayCommand('reload_data');
                      }
                      if (ctx.mounted) Navigator.pop(ctx);
                      setPanelState?.call(() {});
                      onSaved();
                    } catch (e) {
                      if (ctx.mounted) {
                        setDialogState(() => isSubmitting = false);
                        ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
                          SnackBar(
                            content: Text('保存失败: $e'),
                            backgroundColor: Colors.red,
                          ),
                        );
                      }
                    }
                  },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.purpleAccent,
              foregroundColor: Colors.white,
            ),
            child: const Text("确定"),
          ),
        ],
      ),
    ),
  );
}

Future<void> deleteImpactGroup({
  required BuildContext context,
  required Isar isar,
  required ImpactGroup group,
  required void Function(void Function())? setPanelState,
  required VoidCallback onDeleted,
}) async {
  final confirm = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: Theme.of(ctx).colorScheme.surface,
      title: Text("删除分组",
          style: TextStyle(color: Theme.of(ctx).textTheme.bodyLarge?.color)),
      content: Text("确定要删除分组 \"${group.name}\" 吗？\n该分组下的投掷点不会被删除。",
          style: TextStyle(color: Theme.of(ctx).textTheme.bodySmall?.color)),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text("取消")),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text("删除", style: TextStyle(color: Colors.red)),
        ),
      ],
    ),
  );
  if (confirm == true) {
    try {
      await DataService(isar).deleteImpactGroup(group);
      sendOverlayCommand('reload_data');
      setPanelState?.call(() {});
      onDeleted();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('删除失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }
}

Future<void> showRenameImpactPointDialog({
  required BuildContext context,
  required Isar isar,
  ImpactGroup? group,
  Grenade? grenade,
  required VoidCallback onSuccess,
}) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _RenameImpactPointDialog(
      isar: isar,
      group: group,
      grenade: grenade,
      onSuccess: onSuccess,
    ),
  );
}

class _RenameImpactPointDialog extends StatefulWidget {
  final Isar isar;
  final ImpactGroup? group;
  final Grenade? grenade;
  final VoidCallback onSuccess;

  const _RenameImpactPointDialog({
    required this.isar,
    this.group,
    this.grenade,
    required this.onSuccess,
  });

  @override
  State<_RenameImpactPointDialog> createState() =>
      _RenameImpactPointDialogState();
}

class _RenameImpactPointDialogState extends State<_RenameImpactPointDialog> {
  late final TextEditingController _controller;
  String? _errorText;
  bool _isSubmitting = false;

  bool get _isGroup => widget.group != null;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: _isGroup ? widget.group!.name : (widget.grenade?.description ?? ""),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;
    final trimmed = _controller.text.trim();
    if (_isGroup && trimmed.isEmpty) {
      setState(() => _errorText = '分组名称不能为空');
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      final isar = widget.isar;
      final group = widget.group;
      if (group != null) {
        final sameLayerTypeGroups = await isar.impactGroups
            .filter()
            .layerIdEqualTo(group.layerId)
            .typeEqualTo(group.type)
            .findAll();
        final normalizedTarget = normalizeImpactGroupName(trimmed);
        final hasDuplicate = sameLayerTypeGroups.any((other) {
          if (other.id == group.id) return false;
          final dx = other.impactXRatio - group.impactXRatio;
          final dy = other.impactYRatio - group.impactYRatio;
          if (dx * dx + dy * dy >= 0.02 * 0.02) return false;
          return normalizeImpactGroupName(other.name) == normalizedTarget;
        });
        if (hasDuplicate) {
          if (!mounted) return;
          setState(() {
            _errorText = '同一爆点下已存在同名分组';
            _isSubmitting = false;
          });
          return;
        }
        if (group.name.trim() == trimmed) {
          if (mounted) {
            Navigator.pop(context);
          }
          return;
        }

        final oldName = group.name;
        final now = DateTime.now();
        final linkedGrenades = await isar.grenades
            .filter()
            .impactGroupIdEqualTo(group.id)
            .findAll();
        await isar.writeTxn(() async {
          final targetGroup = await isar.impactGroups.get(group.id) ?? group;
          targetGroup.name = trimmed;
          targetGroup.updatedAt = now;
          await isar.impactGroups.put(targetGroup);
          group.name = trimmed;
          group.updatedAt = now;
          for (final g in linkedGrenades) {
            g.updatedAt = now;
            g.hasLocalEdits = true;
            await isar.grenades.put(g);
          }
        });

        // 仅当旧语义键已不再被同层同类型其他分组占用时写入旧名称墓碑
        if (normalizeImpactGroupName(oldName) != normalizedTarget) {
          final layer = await isar.mapLayers.get(group.layerId);
          if (layer != null) {
            await layer.map.load();
            final map = layer.map.value;
            if (map != null) {
              final oldEntityKey = buildImpactGroupTombstoneKey(
                mapName: map.name,
                layerName: layer.name,
                type: group.type,
                name: oldName,
                impactXRatio: group.impactXRatio,
                impactYRatio: group.impactYRatio,
              );
              final remainingGroups = await isar.impactGroups
                  .filter()
                  .layerIdEqualTo(group.layerId)
                  .typeEqualTo(group.type)
                  .findAll();
              final isOldKeyOccupied = remainingGroups.any((other) {
                final otherKey = buildImpactGroupTombstoneKey(
                  mapName: map.name,
                  layerName: layer.name,
                  type: other.type,
                  name: other.name,
                  impactXRatio: other.impactXRatio,
                  impactYRatio: other.impactYRatio,
                );
                return otherKey == oldEntityKey;
              });
              if (!isOldKeyOccupied) {
                await LanSyncLocalStore().upsertEntityTombstones([
                  LanSyncEntityTombstoneEntry(
                    entityType: LanSyncEntityTombstoneType.impactGroup,
                    entityKey: oldEntityKey,
                    mapName: map.name,
                    deletedAt: now.millisecondsSinceEpoch,
                    payload: {
                      'name': oldName,
                      'layerName': layer.name,
                      'type': group.type,
                      'impactXRatio': group.impactXRatio,
                      'impactYRatio': group.impactYRatio,
                    },
                  ),
                ]);
              }
            }
          }
        }

        sendOverlayCommand('reload_data');
        widget.onSuccess();
        if (!mounted) return;
        Navigator.pop(context);
        return;
      }

      var updated = false;
      final grenade = widget.grenade;
      await isar.writeTxn(() async {
        if (grenade != null) {
          final fresh = await isar.grenades.get(grenade.id);
          if (fresh != null) {
            final now = DateTime.now();
            final nextDesc = trimmed.isEmpty ? null : trimmed;
            fresh.description = nextDesc;
            fresh.updatedAt = now;
            fresh.hasLocalEdits = true;
            await isar.grenades.put(fresh);
            grenade.description = nextDesc;
            grenade.updatedAt = now;
            grenade.hasLocalEdits = true;
            updated = true;
          }
        }
      });
      if (updated) {
        sendOverlayCommand('reload_data');
      }
      widget.onSuccess();
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _errorText = '保存失败: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(_isGroup ? "重命名分组" : "重命名爆点"),
      content: TextField(
        controller: _controller,
        enabled: !_isSubmitting,
        decoration: InputDecoration(
          labelText: "名称",
          errorText: _errorText,
        ),
        autofocus: true,
        onChanged: (_) {
          if (_errorText != null) {
            setState(() => _errorText = null);
          }
        },
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.pop(context),
          child: const Text("取消"),
        ),
        TextButton(
          onPressed: _isSubmitting ? null : _submit,
          child: const Text("保存"),
        ),
      ],
    );
  }
}
